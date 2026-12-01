#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

/// 运行配置：默认值 + 环境变量覆盖（部署时也可经 LaunchDaemon plist 传入）。
@interface Config : NSObject

/// 监听地址，0.0.0.0 表示监听所有网卡。
@property (nonatomic, copy, readonly) NSString *listenHost;
/// HTTP 监听端口（阶段二独立于现成 App 的 8080，默认 8090）。
@property (nonatomic, assign, readonly) int listenPort;
/// AVCaptureSession 预设：vga640x480 / 720p / 1080p / photo。
@property (nonatomic, copy, readonly) NSString *sessionPreset;
/// 实时流 JPEG 质量 0~1。
@property (nonatomic, assign, readonly) CGFloat streamJpegQuality;
/// 快照 JPEG 质量 0~1。
@property (nonatomic, assign, readonly) CGFloat snapshotJpegQuality;
/// 实时流输出最大宽度（等比缩放，0 表示不缩放）。
@property (nonatomic, assign, readonly) int streamMaxWidth;
/// 快照输出最大宽度（等比缩放，0 表示不缩放）。
@property (nonatomic, assign, readonly) int snapshotMaxWidth;
/// 是否输出详细日志。
@property (nonatomic, assign, readonly) BOOL verboseLog;
/// 是否开启麦克风音频采集（PCM 直传）。
@property (nonatomic, assign, readonly) BOOL audioOn;
/// 帧陈旧阈值（单调时钟秒数），超过判为陈旧需重建会话。
@property (nonatomic, assign, readonly) NSTimeInterval staleThreshold;
/// 音频输出采样率（Hz），与 AAC 输出率一致，默认 44100。
@property (nonatomic, assign, readonly) int audioSampleRate;
/// 采集分辨率档位：480 / 720 / 1080 / photo。
@property (nonatomic, copy, readonly) NSString *quality;
/// 手机端变焦系数（1.0 为主摄原始视角，数码裁切）。
@property (nonatomic, assign, readonly) CGFloat zoomFactor;

/// RTSP 媒体面端口与路径。
@property (nonatomic, assign, readonly) int rtspPort;
@property (nonatomic, copy, readonly) NSString *rtspPath;
/// 视频编码：帧率、码率(bps，可运行时热切换并持久化)、Profile(baseline/main)、GOP 关键帧间隔。
@property (nonatomic, assign, readonly) int videoFps;
@property (nonatomic, assign, readonly) int videoBitrate;
@property (nonatomic, copy, readonly) NSString *videoProfile;
@property (nonatomic, assign, readonly) int gop;
/// 音频 AAC：输出采样率、码率(bps)。
@property (nonatomic, assign, readonly) int aacSampleRate;
@property (nonatomic, assign, readonly) int aacBitrate;

+ (instancetype)defaultConfig;

/// 档位 -> AVCaptureSessionPreset 映射。
+ (NSString *)presetForQuality:(NSString *)quality;

/// 持久化麦克风音频开关（写入共享 defaults 套件，启动与运行时都读取）。
+ (void)setAudioOn:(BOOL)on;
/// 持久化采集分辨率档位。
+ (void)setQuality:(NSString *)quality;
/// 持久化变焦系数。
+ (void)setZoomFactor:(CGFloat)zoom;
/// 持久化视频码率（bps），运行时热切换；编码器自愈重建后仍按此值配置。
+ (void)setBitrate:(int)bps;

@end
