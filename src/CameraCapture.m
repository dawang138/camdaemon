#import "CameraCapture.h"
#import "Config.h"
#import "FrameStore.h"
#import "AudioStore.h"
#import "MediaStore.h"
#import "H264Encoder.h"
#import "AacEncoder.h"
#import "Logger.h"

#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreGraphics/CoreGraphics.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <ImageIO/ImageIO.h>
#import <UIKit/UIKit.h>
#import <time.h>
#import <math.h>
#import <string.h>

static NSTimeInterval MonoNow(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (NSTimeInterval)ts.tv_sec + (NSTimeInterval)ts.tv_nsec / 1.0e9;
}

@interface CameraCapture () <AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate>
@property (nonatomic, strong) Config *config;
@property (nonatomic, strong) FrameStore *store;
@property (nonatomic, strong) AudioStore *audioStore;
@property (nonatomic, strong) MediaStore *mediaStore;
@property (nonatomic, strong) H264Encoder *h264;
@property (nonatomic, strong) AacEncoder *aac;
@property (nonatomic, assign) BOOL h264Ready;
@property (nonatomic, assign) BOOL aacReady;
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureDeviceInput *input;
@property (nonatomic, weak) AVCaptureDevice *videoDevice;
@property (nonatomic, assign) CGFloat maxZoom;
@property (nonatomic, strong) AVCaptureVideoDataOutput *output;
@property (nonatomic, strong) AVCaptureDeviceInput *audioInput;
@property (nonatomic, strong) AVCaptureAudioDataOutput *audioOutput;
@property (nonatomic, strong) dispatch_queue_t delegateQueue;
@property (nonatomic, strong) dispatch_queue_t encodeQueue;
@property (nonatomic, strong) dispatch_queue_t jpegQueue;
@property (nonatomic, strong) NSLock *pendingLock;
@property (nonatomic, assign) CMSampleBufferRef pendingSample;
@property (nonatomic, assign) BOOL encodeWorkerScheduled;
@property (nonatomic, strong) NSLock *jpegLock;
@property (nonatomic, assign) CVPixelBufferRef jpegPending;
@property (nonatomic, assign) BOOL jpegWorkerScheduled;
@property (nonatomic, strong) dispatch_source_t retryTimer;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL gotFrame;
@property (nonatomic, assign) BOOL sessionBuilt;
@property (nonatomic, assign) NSUInteger retryCount;
@property (nonatomic, assign) NSTimeInterval lastRebuildMono;
@property (nonatomic, assign) NSUInteger jpegTick;
@property (nonatomic, assign) BOOL curAudioOn;
@property (nonatomic, copy) NSString *curQuality;
@property (nonatomic, assign) CGFloat curZoom;
@property (nonatomic, assign) int curFps;
@property (nonatomic, strong) NSLock *statsLock;
@property (nonatomic, assign) NSUInteger capCount;
@property (nonatomic, assign) NSTimeInterval capWindowStart;
@property (nonatomic, assign) NSUInteger encCount;
@property (nonatomic, assign) NSTimeInterval encWindowStart;
@property (nonatomic, assign) NSUInteger encStatFrames;
@property (nonatomic, assign) double encTotalMs;
@property (nonatomic, assign) double encMaxMs;
@property (nonatomic, assign) BOOL occupied;
@property (nonatomic, assign) NSTimeInterval occupiedSince;
@property (nonatomic, assign) NSUInteger occupiedAttempts;
@end

@implementation CameraCapture

- (instancetype)initWithConfig:(Config *)config store:(FrameStore *)store
                     audioStore:(AudioStore *)audioStore mediaStore:(MediaStore *)mediaStore {
    self = [super init];
    if (self) {
        _config = config;
        _store = store;
        _audioStore = audioStore;
        _mediaStore = mediaStore;
        _curAudioOn = config.audioOn;
        _curQuality = [config.quality copy];
        _curZoom = config.zoomFactor;
        _curFps = MAX(1, config.videoFps);
        _encodeQueue = dispatch_queue_create("com.local.camdaemon.encode", DISPATCH_QUEUE_SERIAL);
        _jpegQueue = dispatch_queue_create("com.local.camdaemon.jpeg", DISPATCH_QUEUE_SERIAL);
        _pendingLock = [[NSLock alloc] init];
        _jpegLock = [[NSLock alloc] init];
        _statsLock = [[NSLock alloc] init];
        NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
        [nc addObserver:self selector:@selector(sessionStarted:)
                       name:AVCaptureSessionDidStartRunningNotification object:nil];
        [nc addObserver:self selector:@selector(sessionRuntimeError:)
                       name:AVCaptureSessionRuntimeErrorNotification object:nil];
        [nc addObserver:self selector:@selector(sessionInterrupted:)
                       name:AVCaptureSessionWasInterruptedNotification object:nil];
        [nc addObserver:self selector:@selector(sessionInterruptionEnded:)
                       name:AVCaptureSessionInterruptionEndedNotification object:nil];
        // 唤醒 / 回前台后复查帧是否陈旧，陈旧则重建。
        [nc addObserver:self selector:@selector(onForegroundWake:)
                       name:UIApplicationDidBecomeActiveNotification object:nil];
        [nc addObserver:self selector:@selector(onForegroundWake:)
                       name:UIApplicationWillEnterForegroundNotification object:nil];

        __weak __typeof__(self) wself = self;
        mediaStore.onRequestKeyFrame = ^{
            dispatch_async(_encodeQueue ?: dispatch_get_main_queue(), ^{
                __strong __typeof__(wself) sself = wself;
                if (sself && sself->_h264) [sself->_h264 requestKeyFrame];
            });
        };
    }
    return self;
}

- (void)sessionStarted:(NSNotification *)note {
    SBDebug(@"[camdaemon] 会话通知: DidStartRunning, isRunning=%d", _session.isRunning);
}

- (void)sessionRuntimeError:(NSNotification *)note {
    NSError *err = note.userInfo[AVCaptureSessionErrorKey];
    SBDebug(@"[camdaemon] 会话通知: RuntimeError %@", err ? err.localizedDescription : @"(nil)");
    _gotFrame = NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)),
                   _delegateQueue, ^{ [self rebuildSession]; });
}

- (void)sessionInterrupted:(NSNotification *)note {
    NSNumber *rn = note.userInfo[AVCaptureSessionInterruptionReasonKey];
    NSInteger reason = rn ? rn.integerValue : 0;
    SBDebug(@"[camdaemon] WasInterrupted reason=%ld userInfo=%@", (long)reason, note.userInfo);
    // 后置摄像头被系统相机等另一客户端占用：主动让位，停止采集与推流，把设备让给前台相机。
    if (reason == AVCaptureSessionInterruptionReasonVideoDeviceInUseByAnotherClient) {
        dispatch_async(_delegateQueue, ^{
            [self enterOccupied:@"后置摄像头被另一客户端占用"];
        });
    }
}

- (void)sessionInterruptionEnded:(NSNotification *)note {
    SBDebug(@"[camdaemon] InterruptionEnded，延迟恢复推流");
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                   _delegateQueue, ^{ [self exitOccupied]; });
}

// 进入占用让位态：停会话、释放设备、清编码器与参数集，停止出帧；最后一帧由对端保留。
- (void)enterOccupied:(NSString *)reason {
    if (_occupied) return;
    _occupied = YES;
    _occupiedSince = MonoNow();
    // 保留连续失败计数，供渐进退避；成功出帧后在采集回调里清零。
    SBDebug(@"[camdaemon] 摄像头让位：%@", reason);
    if (_session) { [_session stopRunning]; }
    _session = nil;
    _input = nil;
    _output = nil;
    _audioInput = nil;
    _audioOutput = nil;
    [self resetVideoEncoder];
    [self.mediaStore resetParameters];
    [_aac invalidate]; _aac = nil;
    _aacReady = NO;
    _running = NO;
}

// 退出占用态：重建采集会话恢复推流。
- (void)exitOccupied {
    if (!_occupied) return;
    _occupied = NO;
    _occupiedAttempts++;
    SBDebug(@"[camdaemon] 摄像头已释放，恢复推流（第 %lu 次尝试）", (unsigned long)_occupiedAttempts);
    [self rebuildSession];
}

- (BOOL)isOccupied { return _occupied; }

- (void)onForegroundWake:(NSNotification *)note {
    SBDebug(@"[camdaemon] 唤醒/回前台通知，复查帧龄");
    dispatch_async(_delegateQueue, ^{ [self rebuildIfStale]; });
}

- (BOOL)isRunning { return _running; }

- (void)bumpStat:(NSUInteger *)count start:(NSTimeInterval *)start {
    [_statsLock lock];
    if (*start <= 0) *start = MonoNow();
    (*count)++;
    [_statsLock unlock];
}

- (double)fpsForCount:(NSUInteger *)count start:(NSTimeInterval *)start {
    [_statsLock lock];
    NSTimeInterval now = MonoNow();
    if (*start <= 0) { [_statsLock unlock]; return 0; }
    NSTimeInterval dur = now - *start;
    double fps = dur > 0.05 ? (double)*count / dur : 0;
    if (dur >= 2.0) { *count = 0; *start = now; }
    [_statsLock unlock];
    return fps;
}

- (double)captureFps { return [self fpsForCount:&_capCount start:&_capWindowStart]; }
- (double)encodeFps { return [self fpsForCount:&_encCount start:&_encWindowStart]; }

- (double)encodeAvgMs {
    [_statsLock lock];
    double avg = _encStatFrames > 0 ? _encTotalMs / (double)_encStatFrames : 0;
    [_statsLock unlock];
    return avg;
}

- (double)encodeMaxMs {
    [_statsLock lock];
    double m = _encMaxMs;
    [_statsLock unlock];
    return m;
}

- (NSTimeInterval)frameAge {
    Frame *f = _store.latestFrame;
    if (!f) return HUGE_VAL;
    return MonoNow() - f.monotonic;
}

- (BOOL)isStale {
    // 尚未出过首帧（启动窗口期）不判陈旧，避免新会话刚建、无帧时被自愈逻辑反复重建。
    if (!_gotFrame) return NO;
    return [self frameAge] > _config.staleThreshold;
}

- (void)setAudioOn:(BOOL)on {
    if (_curAudioOn == on) return;   // 值未变，避免重复重建会话
    _curAudioOn = on;
    [Config setAudioOn:on];
    SBDebug(@"[camdaemon] 音频开关切换 -> %d（重建会话挂/卸麦克风）", (int)on);
    if (!on) [_audioStore clear];
    if (!_delegateQueue) { [self rebuildSession]; return; }
    dispatch_async(_delegateQueue, ^{ [self rebuildSession]; });
}

- (void)tryStartRunning {
    if (!_session) return;
    if (_session.isRunning) { _running = YES; return; }
    _retryCount++;
    SBDebug(@"[camdaemon] tryStartRunning 第 %lu 次", (unsigned long)_retryCount);
    [_session startRunning];
    SBDebug(@"[camdaemon] startRunning 后 isRunning=%d", _session.isRunning);
    _running = _session.isRunning;
}

- (void)rebuildSession {
    SBDebug(@"[camdaemon] 重建采集会话");
    [self buildSession];
    [self tryStartRunning];
}

// 陈旧且距上次重建超过退避窗口（10s）才重建，避免反复抖动。
- (void)rebuildIfStale {
    if (!_session) return;
    if (!_session.isRunning) { [self tryStartRunning]; return; }
    if ([self isStale]) {
        NSTimeInterval now = MonoNow();
        if (now - _lastRebuildMono > 10.0) {
            _lastRebuildMono = now;
            SBDebug(@"[camdaemon] 帧陈旧 %.1fs，重建会话", [self frameAge]);
            [self rebuildSession];
        }
    }
}

// 定时兜底：会话未跑起来则重试；在跑但帧陈旧则（退避）重建。
- (void)startRetryTimer {
    if (_retryTimer) return;
    _retryTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _delegateQueue);
    dispatch_source_set_timer(_retryTimer, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                              2 * NSEC_PER_SEC, 1 * NSEC_PER_SEC);
    __weak __typeof__(self) wself = self;
    dispatch_source_set_event_handler(_retryTimer, ^{
        __strong __typeof__(wself) sself = wself;
        if (!sself) return;
        if (sself->_occupied) {
            // 占用兜底：渐进退避试探恢复。首次让出 2s 即探一次；若重建后仍被占用，
            // 退避按 2→4→6→8s 递增封顶，避免相机仍在前台时高频反复重建会话抖动。
            NSUInteger n = sself->_occupiedAttempts;
            NSTimeInterval cooldown = MIN(8.0, 2.0 + (double)n * 2.0);
            if (MonoNow() - sself->_occupiedSince > cooldown) {
                [sself exitOccupied];
            }
        } else {
            [sself rebuildIfStale];
        }
    });
    dispatch_resume(_retryTimer);
}

- (BOOL)start:(NSError **)error {
    AVAuthorizationStatus status = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    NSString *st;
    switch (status) {
        case AVAuthorizationStatusNotDetermined: st = @"NotDetermined"; break;
        case AVAuthorizationStatusRestricted:    st = @"Restricted"; break;
        case AVAuthorizationStatusDenied:        st = @"Denied"; break;
        case AVAuthorizationStatusAuthorized:    st = @"Authorized"; break;
        default: st = @"Unknown"; break;
    }
    SBDebug(@"[camdaemon] 摄像头授权状态: %@ (%d)", st, (int)status);
    if (status == AVAuthorizationStatusDenied || status == AVAuthorizationStatusRestricted) {
        if (error) *error = [NSError errorWithDomain:@"CamDaemon" code:1
            userInfo:@{NSLocalizedDescriptionKey: [NSString stringWithFormat:@"摄像头权限%@(%d)", st, (int)status]}];
        return NO;
    }

    if (_config.audioOn) {
        AVAuthorizationStatus ast = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeAudio];
        SBDebug(@"[camdaemon] 麦克风授权状态: %d", (int)ast);
    }

    if (![self buildSession]) {
        if (error) *error = [NSError errorWithDomain:@"CamDaemon" code:2
            userInfo:@{NSLocalizedDescriptionKey: @"未找到后置摄像头设备"}];
        return NO;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                   _delegateQueue, ^{ [self tryStartRunning]; });
    [self startRetryTimer];
    _running = YES;
    return YES;
}

- (BOOL)buildSession {
    if (_session) { [_session stopRunning]; _session = nil; }
    _input = nil;
    _output = nil;
    _audioInput = nil;
    _audioOutput = nil;

    [self resetVideoEncoder];
    [self.mediaStore resetParameters];
    [_aac invalidate]; _aac = nil;
    _aacReady = NO;

    _session = [[AVCaptureSession alloc] init];
    NSString *preset = [Config presetForQuality:_config.quality];
    if ([_session canSetSessionPreset:preset]) _session.sessionPreset = preset;
    else _session.sessionPreset = _config.sessionPreset;

    AVCaptureDevice *device = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo];
    if (!device) return NO;
    _videoDevice = device;
    _maxZoom = device.maxAvailableVideoZoomFactor;

    // 按目标帧率挑选采集格式：遍历 formats 的帧率范围（不依赖被裁剪的尺寸枚举 API），
    // 选中支持目标帧率的第一个格式；再用 min/max frame duration 锁定恒定帧率。
    int targetFps = MAX(1, _curFps);
    NSError *fpsErr = nil;
    if ([device lockForConfiguration:&fpsErr]) {
        NSMutableArray<NSString *> *rangeLog = [NSMutableArray array];
        AVCaptureDeviceFormat *picked = nil;
        for (NSUInteger i = 0; i < device.formats.count; i++) {
            AVCaptureDeviceFormat *fmt = device.formats[i];
            NSMutableArray<NSString *> *ranges = [NSMutableArray array];
            BOOL supports = NO;
            for (AVFrameRateRange *r in fmt.videoSupportedFrameRateRanges) {
                [ranges addObject:[NSString stringWithFormat:@"%.0f~%.0f", r.minFrameRate, r.maxFrameRate]];
                if (r.maxFrameRate >= targetFps) supports = YES;
            }
            [rangeLog addObject:[NSString stringWithFormat:@"#%lu[%@]",
                                 (unsigned long)i, [ranges componentsJoinedByString:@","]]];
            if (!picked && supports) picked = fmt;
        }
        SBDebug(@"[camdaemon] 后置 formats 帧率: %@", [rangeLog componentsJoinedByString:@" "]);

        if (picked) {
            device.activeFormat = picked;
            SBDebug(@"[camdaemon] 选中支持 %d fps 的采集格式", targetFps);
        } else {
            SBDebug(@"[camdaemon] 无支持 %d fps 的格式，沿用默认格式", targetFps);
        }
        device.activeVideoMinFrameDuration = CMTimeMake(1, targetFps);
        device.activeVideoMaxFrameDuration = CMTimeMake(1, targetFps);
        [device unlockForConfiguration];
    } else {
        SBDebug(@"[camdaemon] 帧率约束锁定失败: %@", fpsErr.localizedDescription);
    }
    SBDebug(@"[camdaemon] device: position=%ld uniqueID=%@ name=%@ activeFormat=%@ quality=%@ preset=%@ maxZoom=%.2f",
          (long)device.position, device.uniqueID, device.localizedName,
          device.activeFormat.formatDescription != nil ? @"yes" : @"no",
          _config.quality, _session.sessionPreset, _maxZoom);

    _input = [AVCaptureDeviceInput deviceInputWithDevice:device error:NULL];
    if (!_input) return NO;

    _output = [[AVCaptureVideoDataOutput alloc] init];
    _output.alwaysDiscardsLateVideoFrames = YES;
    _output.videoSettings = @{(id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA)};

    if (!_delegateQueue) _delegateQueue = dispatch_queue_create("com.local.camdaemon.capture", DISPATCH_QUEUE_SERIAL);
    [_output setSampleBufferDelegate:self queue:_delegateQueue];

    BOOL canIn = [_session canAddInput:_input];
    BOOL canOut = [_session canAddOutput:_output];
    SBDebug(@"[camdaemon] canAddInput=%d canAddOutput=%d", canIn, canOut);
    if (canIn) [_session addInput:_input];
    if (canOut) [_session addOutput:_output];

    // 麦克风音频采集（PCM 直传）。
    if (_config.audioOn) {
        AVCaptureDevice *mic = [AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeAudio];
        if (mic) {
            _audioInput = [AVCaptureDeviceInput deviceInputWithDevice:mic error:NULL];
            _audioOutput = [[AVCaptureAudioDataOutput alloc] init];
            [_audioOutput setSampleBufferDelegate:self queue:_delegateQueue];
            if (_audioInput && [_session canAddInput:_audioInput]) {
                [_session addInput:_audioInput];
                SBDebug(@"[camdaemon] 麦克风输入已挂载");
            } else {
                SBDebug(@"[camdaemon] 麦克风输入挂接失败");
            }
            if (_audioOutput && [_session canAddOutput:_audioOutput]) {
                [_session addOutput:_audioOutput];
            }
        } else {
            SBDebug(@"[camdaemon] 未找到麦克风设备");
        }
    }

    SBDebug(@"[camdaemon] session inputs=%lu outputs=%lu",
          (unsigned long)_session.inputs.count, (unsigned long)_session.outputs.count);

    [self applyZoom];
    _sessionBuilt = YES;
    return YES;
}

- (void)applyZoom {
    AVCaptureDevice *d = _videoDevice;
    if (!d) return;
    CGFloat lo = d.minAvailableVideoZoomFactor;
    CGFloat hi = d.maxAvailableVideoZoomFactor;
    CGFloat z = MAX(lo, MIN(hi, _config.zoomFactor));
    NSError *err = nil;
    if ([d lockForConfiguration:&err]) {
        d.videoZoomFactor = z;
        [d unlockForConfiguration];
        SBDebug(@"[camdaemon] zoom=%.2f (range %.2f~%.2f)", z, lo, hi);
    } else {
        SBDebug(@"[camdaemon] 变焦锁定失败: %@", err.localizedDescription);
    }
}

- (void)setQuality:(NSString *)quality {
    if (!quality.length) return;
    if ([_curQuality isEqualToString:quality]) return;   // 档位未变，避免重复重建会话
    _curQuality = [quality copy];
    [Config setQuality:quality];
    SBDebug(@"[camdaemon] 分辨率档位 -> %@（重建会话）", quality);
    if (!_delegateQueue) { [self rebuildSession]; return; }
    dispatch_async(_delegateQueue, ^{ [self rebuildSession]; });
}

- (void)setZoomFactor:(CGFloat)zoom {
    if (fabs(_curZoom - zoom) < 0.001) return;   // 倍数未变，避免重复锁定设备
    _curZoom = zoom;
    [Config setZoomFactor:zoom];
    dispatch_async(_delegateQueue ?: dispatch_get_main_queue(), ^{ [self applyZoom]; });
}

- (void)setVideoFps:(int)fps {
    if (fps <= 0) return;
    if (_curFps == fps) return;   // 帧率未变，避免重复重建会话
    _curFps = fps;
    [Config setVideoFps:fps];
    SBDebug(@"[camdaemon] 视频帧率 -> %d fps（重建会话）", fps);
    if (!_delegateQueue) { [self rebuildSession]; return; }
    dispatch_async(_delegateQueue, ^{ [self rebuildSession]; });
}

- (CGFloat)currentZoomFactor { return _videoDevice ? _videoDevice.videoZoomFactor : _config.zoomFactor; }
- (CGFloat)maxZoomFactor { return _maxZoom > 0 ? _maxZoom : 5.0; }

- (void)resetVideoEncoder {
    // 视频编码器只在编码队列访问；重建/停止时用同步屏障清理，避免与 worker 并发。
    void (^teardown)(void) = ^{
        [_h264 invalidate]; _h264 = nil; _h264Ready = NO;
        [_pendingLock lock];
        if (_pendingSample) { CFRelease(_pendingSample); _pendingSample = NULL; }
        _encodeWorkerScheduled = NO;
        [_pendingLock unlock];
        [_jpegLock lock];
        if (_jpegPending) { CVPixelBufferRelease(_jpegPending); _jpegPending = NULL; }
        _jpegWorkerScheduled = NO;
        [_jpegLock unlock];
    };
    if (_encodeQueue) {
        dispatch_sync(_encodeQueue, teardown);
    } else {
        teardown();
    }
}

- (void)stop {
    if (_retryTimer) { dispatch_source_cancel(_retryTimer); _retryTimer = nil; }
    if (_session) [_session stopRunning];
    _session = nil;
    _input = nil;
    _output = nil;
    _audioInput = nil;
    _audioOutput = nil;
    [self resetVideoEncoder];
    [self.mediaStore resetParameters];
    [_aac invalidate]; _aac = nil;
    _aacReady = NO;
    _running = NO;
}

#pragma mark - AVCaptureVideoDataOutputSampleBufferDelegate

- (void)captureOutput:(AVCaptureOutput *)output
    didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer
    fromConnection:(AVCaptureConnection *)connection {

    if (output == _audioOutput) {
        [self handleAudioSampleBuffer:sampleBuffer];
        return;
    }

    @autoreleasepool {
        CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
        if (!pixelBuffer) return;

        // 采集端真实回调计数（节流前），用于和编码喂入帧率对比定位丢帧层级。
        [self bumpStat:&_capCount start:&_capWindowStart];
        // 已恢复出帧：清掉占用退避计数，下次让位重新从短间隔起探。
        if (_occupiedAttempts > 0) _occupiedAttempts = 0;

        // 不在采集回调做时间节流：编码单帧耗时不足 1ms，积压帧由“最新帧覆盖”
        // 入队机制自然丢弃；旧的固定间隔节流在 30fps 网格上会把帧率压到一半。

        if (!_gotFrame) {
            _gotFrame = YES;
            SBDebug(@"[camdaemon] 首帧到达: %zux%zu",
                  CVPixelBufferGetWidth(pixelBuffer), CVPixelBufferGetHeight(pixelBuffer));
        }

        // 采集回调只 retain 最新帧并投递到独立编码队列；H.264 在编码队列消费，
        // JPEG 快照另投独立队列，避免重活阻塞 AVCapture 回调节奏。
        [self enqueueSample:sampleBuffer];
    }
}

// 最新帧覆盖入队：旧帧直接释放，只保留待编码的最新一帧。
- (void)enqueueSample:(CMSampleBufferRef)sampleBuffer {
    [_pendingLock lock];
    if (_pendingSample) { CFRelease(_pendingSample); _pendingSample = NULL; }
    CFRetain(sampleBuffer);
    _pendingSample = sampleBuffer;
    BOOL schedule = !_encodeWorkerScheduled;
    if (schedule) _encodeWorkerScheduled = YES;
    [_pendingLock unlock];
    if (schedule) dispatch_async(_encodeQueue, ^{ [self consumePendingSample]; });
}

// 编码队列 worker：取最新待编码帧做 H.264 硬编；JPEG 快照另投独立队列。期间若又来帧则继续调度。
- (void)consumePendingSample {
    [_pendingLock lock];
    CMSampleBufferRef sb = _pendingSample;
    _pendingSample = NULL;
    [_pendingLock unlock];

    if (!sb) {
        [_pendingLock lock]; _encodeWorkerScheduled = NO; [_pendingLock unlock];
        return;
    }

    @autoreleasepool {
        CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sb);
        if (pixelBuffer) {
            int pw = (int)CVPixelBufferGetWidth(pixelBuffer);
            int ph = (int)CVPixelBufferGetHeight(pixelBuffer);

            // H.264 硬编（懒建），产物写入 MediaStore 供 RTSP 分发。
            if (!_h264 && !_h264Ready) {
                _h264Ready = YES;
                H264Encoder *enc = [[H264Encoder alloc] init];
                NSError *encErr = nil;
                BOOL ok = [enc configureWithWidth:pw height:ph
                                               fps:_curFps
                                           bitrate:_config.videoBitrate
                                           profile:_config.videoProfile
                                               gop:_config.gop
                                             error:&encErr];
                if (ok) {
                    __weak __typeof__(self) wself = self;
                    __weak H264Encoder *wenc = enc;
                    enc.onVideoSample = ^(NSData *nal, BOOL isKey, int64_t pts, int w, int h) {
                        __strong __typeof__(wself) sself = wself;
                        if (!sself) return;
                        __strong H264Encoder *enc2 = wenc;
                        // 新档位参数集直接覆盖，不能沿用旧 SPS/PPS。
                        if (enc2.sps) sself.mediaStore.sps = enc2.sps;
                        if (enc2.pps) sself.mediaStore.pps = enc2.pps;
                        VideoSample *sample = [[VideoSample alloc] init];
                        sample.nal = nal;
                        sample.isKey = isKey;
                        sample.pts = pts;
                        sample.width = w;
                        sample.height = h;
                        [sself.mediaStore setVideoSample:sample];
                    };
                    _h264 = enc;
                    SBDebug(@"[camdaemon] H264 编码器就绪 %dx%d @%d fps %d bps",
                            pw, ph, _curFps, _config.videoBitrate);
                } else {
                    SBDebug(@"[camdaemon] H264 配置失败: %@", encErr.localizedDescription);
                    _h264 = nil;
                }
            }
            if (_h264) {
                [self bumpStat:&_encCount start:&_encWindowStart];
                NSTimeInterval et0 = MonoNow();
                [_h264 encodeSampleBuffer:sb];
                double edMs = (MonoNow() - et0) * 1000.0;
                [_statsLock lock];
                _encStatFrames++;
                _encTotalMs += edMs;
                if (edMs > _encMaxMs) _encMaxMs = edMs;
                [_statsLock unlock];
            }

            // JPEG 快照降频：每 3 帧送一张到独立快照队列异步编码，
            // CPU 编码不阻塞视频 H.264 编码 worker。
            self.jpegTick++;
            if (self.jpegTick % 3 == 0) {
                [self enqueueJpeg:pixelBuffer width:pw height:ph];
            }
        }
    }

    CFRelease(sb);

    [_pendingLock lock];
    BOOL more = (_pendingSample != NULL);
    if (!more) _encodeWorkerScheduled = NO;
    [_pendingLock unlock];
    if (more) dispatch_async(_encodeQueue, ^{ [self consumePendingSample]; });
}

// 快照队列：最新帧覆盖入队，JPEG 在独立低优先级队列异步编码，不占用视频编码 worker。
- (void)enqueueJpeg:(CVPixelBufferRef)pixelBuffer width:(int)pw height:(int)ph {
    CVPixelBufferRetain(pixelBuffer);
    [_jpegLock lock];
    if (_jpegPending) { CVPixelBufferRelease(_jpegPending); _jpegPending = NULL; }
    _jpegPending = pixelBuffer;
    BOOL schedule = !_jpegWorkerScheduled;
    if (schedule) _jpegWorkerScheduled = YES;
    [_jpegLock unlock];
    if (schedule) dispatch_async(_jpegQueue, ^{ [self consumeJpeg]; });
}

- (void)consumeJpeg {
    [_jpegLock lock];
    CVPixelBufferRef pb = _jpegPending;
    _jpegPending = NULL;
    [_jpegLock unlock];

    if (!pb) {
        [_jpegLock lock]; _jpegWorkerScheduled = NO; [_jpegLock unlock];
        return;
    }

    @autoreleasepool {
        int pw = (int)CVPixelBufferGetWidth(pb);
        int ph = (int)CVPixelBufferGetHeight(pb);
        NSData *jpeg = [self encodeJpeg:pb
                                quality:_config.streamJpegQuality
                                maxWidth:_config.streamMaxWidth];
        if (jpeg) {
            Frame *frame = [[Frame alloc] init];
            frame.jpeg = jpeg;
            frame.width = pw;
            frame.height = ph;
            frame.capturedAt = [NSDate date];
            [_store setFrame:frame];
        }
    }

    CVPixelBufferRelease(pb);

    [_jpegLock lock];
    BOOL more = (_jpegPending != NULL);
    if (!more) _jpegWorkerScheduled = NO;
    [_jpegLock unlock];
    if (more) dispatch_async(_jpegQueue, ^{ [self consumeJpeg]; });
}

#pragma mark - 音频 PCM 转换

// 将音频样本缓冲转成目标采样率、单声道、S16 PCM；写进 AudioStore。
- (void)handleAudioSampleBuffer:(CMSampleBufferRef)sb {
    if (!_audioStore) return;
    @autoreleasepool {
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(sb);
    if (!fmt) return;
    const AudioStreamBasicDescription *asbd = CMAudioFormatDescriptionGetStreamBasicDescription((CMAudioFormatDescriptionRef)fmt);
    if (!asbd) return;

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return;
    size_t byteLen = CMBlockBufferGetDataLength(bb);
    if (byteLen == 0) return;

    NSMutableData *raw = [NSMutableData dataWithLength:byteLen];
    CMBlockBufferCopyDataBytes(bb, 0, byteLen, raw.mutableBytes);

    int inRate = (int)asbd->mSampleRate;
    int inCh = asbd->mChannelsPerFrame;
    BOOL isFloat = (asbd->mFormatID == kAudioFormatLinearPCM && asbd->mBitsPerChannel == 32);
    BOOL isInterleaved = !(asbd->mFormatFlags & kAudioFormatFlagIsNonInterleaved);
    int targetRate = _config.audioSampleRate;

    // 先解析为单声道浮点序列。
    size_t perFrame = asbd->mBitsPerChannel / 8;
    size_t inFrames;
    if (isInterleaved) {
        inFrames = byteLen / (perFrame * inCh);
    } else {
        inFrames = byteLen / perFrame; // 非交错：取第一声道近似
    }

    NSMutableArray *mono = [NSMutableArray arrayWithCapacity:inFrames];
    const char *bytes = raw.bytes;
    for (size_t i = 0; i < inFrames; i++) {
        float acc = 0;
        for (int c = 0; c < inCh; c++) {
            size_t off;
            if (isInterleaved) off = (i * inCh + c) * perFrame;
            else off = i * perFrame;
            if (off + perFrame > byteLen) break;
            float v = 0;
            if (isFloat) {
                float f; memcpy(&f, bytes + off, sizeof(f)); v = f;
            } else {
                int16_t s; memcpy(&s, bytes + off, sizeof(s)); v = s / 32768.0f;
            }
            acc += v;
        }
        if (inCh > 1) acc /= (float)inCh;
        [mono addObject:@(acc)];
    }

    // AAC 编码（懒建），raw AAC 帧写入 MediaStore 供 RTSP 分发。
    if (mono.count > 0) {
        float *fbuf = (float *)malloc(mono.count * sizeof(float));
        for (NSUInteger i = 0; i < mono.count; i++) {
            fbuf[i] = [mono[i] floatValue];
        }
        if (!_aac && !_aacReady) {
            _aacReady = YES;
            AacEncoder *aac = [[AacEncoder alloc] init];
            NSError *aErr = nil;
            BOOL ok = [aac configureWithSrcRate:inRate dstRate:_config.aacSampleRate
                                      channels:1 bitrate:_config.aacBitrate error:&aErr];
            if (ok) {
                __weak __typeof__(self) wself = self;
                aac.onAudioSample = ^(NSData *aacData, int64_t pts) {
                    __strong __typeof__(wself) sself = wself;
                    if (!sself) return;
                    AudioSample *sample = [[AudioSample alloc] init];
                    sample.aac = aacData;
                    sample.pts = pts;
                    [sself.mediaStore setAudioSample:sample];
                };
                _aac = aac;
                SBDebug(@"[camdaemon] AAC 编码器就绪 %d->%d Hz %d bps",
                        inRate, _config.aacSampleRate, _config.aacBitrate);
            } else {
                SBDebug(@"[camdaemon] AAC 配置失败: %@", aErr.localizedDescription);
                _aac = nil;
            }
        }
        if (_aac) {
            [_aac encodeFloat:fbuf count:mono.count];
        }
        free(fbuf);
    }

    // 线性抽点重采样到目标采样率。
    NSMutableData *pcm = [NSMutableData data];
    if (inRate <= 0) inRate = targetRate;
    double step = (double)inRate / (double)targetRate;
    for (int t = 0; ; t++) {
        double src = t * step;
        if (src >= mono.count) break;
        size_t i0 = (size_t)floor(src);
        size_t i1 = MIN(i0 + 1, mono.count - 1);
        float f0 = [mono[i0] floatValue];
        float f1 = [mono[i1] floatValue];
        float frac = (float)(src - i0);
        float v = f0 + (f1 - f0) * frac;
        v = MAX(-1.0f, MIN(1.0f, v));
        int16_t s16 = (int16_t)lroundf(v * 32767.0f);
        [pcm appendBytes:&s16 length:sizeof(s16)];
    }

    if (pcm.length > 0) {
        [_audioStore setPcmData:pcm sampleRate:targetRate channels:1 bits:16];
    }
    }
}

#pragma mark - 编码辅助（纯 CoreGraphics/CPU，不初始化 GL/EAGL/CoreImage）

- (NSData *)encodeJpeg:(CVPixelBufferRef)pixelBuffer quality:(CGFloat)q maxWidth:(int)maxWidth {
    CVPixelBufferLockBaseAddress(pixelBuffer, 0);
    void *baseAddress = CVPixelBufferGetBaseAddress(pixelBuffer);
    size_t srcW = CVPixelBufferGetWidth(pixelBuffer);
    size_t srcH = CVPixelBufferGetHeight(pixelBuffer);
    size_t bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer);

    if (!baseAddress) {
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
        return nil;
    }

    CGColorSpaceRef colorSpace = CGColorSpaceCreateDeviceRGB();
    CGBitmapInfo bitmapInfo = kCGImageAlphaPremultipliedFirst | kCGBitmapByteOrder32Little;

    CGContextRef srcContext = CGBitmapContextCreate(baseAddress, srcW, srcH, 8, bytesPerRow, colorSpace, bitmapInfo);
    if (!srcContext) {
        CGColorSpaceRelease(colorSpace);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
        return nil;
    }

    CGImageRef sourceImage = CGBitmapContextCreateImage(srcContext);
    CGContextRelease(srcContext);
    if (!sourceImage) {
        CGColorSpaceRelease(colorSpace);
        CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
        return nil;
    }

    size_t dstW = srcW;
    size_t dstH = srcH;
    if (maxWidth > 0 && srcW > (size_t)maxWidth) {
        CGFloat scale = (CGFloat)maxWidth / (CGFloat)srcW;
        dstW = (size_t)maxWidth;
        dstH = (size_t)(srcH * scale);
    }

    CGImageRef outputImage = sourceImage;
    CGContextRef dstContext = NULL;
    if (dstW != srcW || dstH != srcH) {
        dstContext = CGBitmapContextCreate(NULL, dstW, dstH, 8, 0, colorSpace, bitmapInfo);
        if (dstContext) {
            CGContextDrawImage(dstContext, CGRectMake(0, 0, dstW, dstH), sourceImage);
            CGImageRef scaled = CGBitmapContextCreateImage(dstContext);
            if (scaled) {
                outputImage = scaled;
            } else {
                CGImageRelease(sourceImage);
                sourceImage = NULL;
                CGColorSpaceRelease(colorSpace);
                CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
                return nil;
            }
        }
    }

    // 直接用 CoreGraphics ImageIO 编码 JPEG（后台线程安全），不经 UIKit UIImage。
    NSMutableData *data = [NSMutableData data];
    NSData *result = nil;
    CGImageDestinationRef dest = CGImageDestinationCreateWithData(
        (__bridge CFMutableDataRef)data, CFSTR("public.jpeg"), 1, NULL);
    if (dest) {
        NSDictionary *props = @{(id)kCGImageDestinationLossyCompressionQuality: @(q)};
        CGImageDestinationAddImage(dest, outputImage, (__bridge CFDictionaryRef)props);
        CGImageDestinationFinalize(dest);
        CFRelease(dest);
        result = data;
    }

    if (dstContext) {
        CGContextRelease(dstContext);
        if (outputImage != sourceImage) CGImageRelease(outputImage);
    }
    if (sourceImage) CGImageRelease(sourceImage);
    CGColorSpaceRelease(colorSpace);
    CVPixelBufferUnlockBaseAddress(pixelBuffer, 0);
    return result;
}

@end
