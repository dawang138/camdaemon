#import "H264Encoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import "Logger.h"

@interface H264Encoder () {
    VTCompressionSessionRef _session;
    int _width;
    int _height;
    NSData *_sps;
    NSData *_pps;
    NSUInteger _diagCount;
    BOOL _forceKeyNext;
}
@property (nonatomic, copy, nullable) NSData *sps;
@property (nonatomic, copy, nullable) NSData *pps;
- (void)handleEncoded:(CMSampleBufferRef)sampleBuffer;
- (void)dispatchNal:(NSData *)nal isSync:(BOOL)isSync pts90:(int64_t)pts90;
@end

// 按 Annex-B 起始码（00 00 00 01 / 00 00 01）拆分出各 NAL。
static NSArray<NSData *> *SplitAnnexB(const uint8_t *bytes, size_t len) {
    NSMutableArray<NSData *> *out = [NSMutableArray array];
    NSMutableArray<NSNumber *> *starts = [NSMutableArray array];
    for (size_t i = 0; i + 3 <= len; i++) {
        if (bytes[i] == 0 && bytes[i + 1] == 0 && bytes[i + 2] == 1) {
            [starts addObject:@(i + 3)];
        } else if (i + 4 <= len && bytes[i] == 0 && bytes[i + 1] == 0 &&
                   bytes[i + 2] == 0 && bytes[i + 3] == 1) {
            [starts addObject:@(i + 4)];
        }
    }
    for (NSUInteger k = 0; k < starts.count; k++) {
        NSUInteger s = [starts[k] unsignedIntegerValue];
        NSUInteger e = (k + 1 < starts.count) ? [starts[k + 1] unsignedIntegerValue] - 4 : len;
        if (e > s) [out addObject:[NSData dataWithBytes:bytes + s length:e - s]];
    }
    return out;
}

static void OutputCallback(void *refCon, void *srcRefCon, OSStatus status,
                           VTEncodeInfoFlags flags, CMSampleBufferRef sampleBuffer) {
    H264Encoder *enc = (__bridge H264Encoder *)refCon;
    if (status != noErr || !sampleBuffer) return;
    [enc handleEncoded:sampleBuffer];
}

@implementation H264Encoder

@synthesize sps = _sps;
@synthesize pps = _pps;

- (void)dealloc {
    [self invalidate];
}

- (BOOL)configureWithWidth:(int)w height:(int)h fps:(int)fps bitrate:(int)bps
                   profile:(NSString *)profile gop:(int)gop error:(NSError **)err {
    [self invalidate];
    _width = w;
    _height = h;

    CFStringRef profileLevel = CFStringCompare((__bridge CFStringRef)profile, CFSTR("main"), 0) == 0
        ? kVTProfileLevel_H264_Main_AutoLevel
        : kVTProfileLevel_H264_Baseline_AutoLevel;

    OSStatus st = VTCompressionSessionCreate(
        kCFAllocatorDefault, w, h, kCMVideoCodecType_H264,
        NULL, NULL, NULL, OutputCallback, (__bridge void *)self, &_session);
    if (st != noErr || !_session) {
        SBDebug(@"[h264] session create failed st=%d", (int)st);
        if (err) *err = [NSError errorWithDomain:@"H264Encoder" code:(int)st
            userInfo:@{NSLocalizedDescriptionKey: @"VTCompressionSessionCreate 失败"}];
        return NO;
    }

    VTSessionSetProperty(_session, kVTCompressionPropertyKey_ProfileLevel, profileLevel);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate, (__bridge CFTypeRef)@(bps));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_ExpectedFrameRate, (__bridge CFTypeRef)@(fps));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_MaxKeyFrameInterval, (__bridge CFTypeRef)@(gop));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    // main profile 启用 CABAC（同码率压缩效率更高、细节更好）；baseline 仍用 CAVLC。
    CFStringRef entropyMode = CFStringCompare((__bridge CFStringRef)profile, CFSTR("main"), 0) == 0
        ? kVTH264EntropyMode_CABAC
        : kVTH264EntropyMode_CAVLC;
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_H264EntropyMode, entropyMode);
    // 新会话首帧强制 IDR，避免客户端从旧参考帧状态接到新档位码流导致花屏。
    _forceKeyNext = YES;
    return YES;
}

- (OSStatus)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!_session) return -1;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return -1;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMTime dur = CMSampleBufferGetDuration(sampleBuffer);

    NSDictionary *props = nil;
    CFDictionaryRef frameProps = NULL;
    if (_forceKeyNext) {
        props = @{ (__bridge NSString *)kVTEncodeFrameOptionKey_ForceKeyFrame: @(YES) };
        frameProps = (__bridge CFDictionaryRef)props;
        _forceKeyNext = NO;
    }

    VTEncodeInfoFlags flags;
    OSStatus st = VTCompressionSessionEncodeFrame(_session, pb, pts, dur, frameProps, NULL, &flags);
    if (st != noErr) SBDebug(@"[h264] encodeFrame st=%d", (int)st);
    return st;
}

- (void)requestKeyFrame {
    _forceKeyNext = YES;
}

- (OSStatus)updateBitrate:(int)bps {
    if (!_session) return -1;
    // 仅改 AverageBitRate，编码器与采集会话均不重建，推流不中断、不产生花屏。
    OSStatus st = VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate,
                                       (__bridge CFTypeRef)@(bps));
    if (st != noErr) SBDebug(@"[h264] updateBitrate failed st=%d bps=%d", (int)st, bps);
    return st;
}

- (void)handleEncoded:(CMSampleBufferRef)sb {
    BOOL isSync = YES;
    CFArrayRef atts = CMSampleBufferGetSampleAttachmentsArray(sb, false);
    if (atts && CFArrayGetCount(atts) > 0) {
        CFDictionaryRef att = CFArrayGetValueAtIndex(atts, 0);
        CFBooleanRef notSync = CFDictionaryGetValue(att, kCMSampleAttachmentKey_NotSync);
        if (notSync && CFBooleanGetValue(notSync)) isSync = NO;
    }

    CMBlockBufferRef bb = CMSampleBufferGetDataBuffer(sb);
    if (!bb) return;
    size_t len = CMBlockBufferGetDataLength(bb);
    if (len == 0) return;

    // VideoToolbox 把 SPS/PPS 放在 format description 中（data buffer 只含 slice/SEI/IDR），
    // 用公开 API 从描述里取出参数集缓存，供 SDP sprop-parameter-sets 使用。
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (fd) {
        CMVideoFormatDescriptionRef vfd = (CMVideoFormatDescriptionRef)fd;
        const uint8_t *spsPtr = NULL; size_t spsLen = 0; size_t spsCount = 0;
        int nalHdrLen = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(vfd, 0, &spsPtr, &spsLen, &spsCount, &nalHdrLen) == noErr && spsLen > 0) {
            self.sps = [NSData dataWithBytes:spsPtr length:spsLen];
        }
        const uint8_t *ppsPtr = NULL; size_t ppsLen = 0; size_t ppsCount = 0;
        if (CMVideoFormatDescriptionGetH264ParameterSetAtIndex(vfd, 1, &ppsPtr, &ppsLen, &ppsCount, NULL) == noErr && ppsLen > 0) {
            self.pps = [NSData dataWithBytes:ppsPtr length:ppsLen];
        }
        if (_diagCount < 2) {
            SBDebug(@"[h264] fd params: sps=%lu pps=%lu", (unsigned long)spsLen, (unsigned long)ppsLen);
            _diagCount++;
        }
    }

    NSMutableData *data = [NSMutableData dataWithLength:len];
    CMBlockBufferCopyDataBytes(bb, 0, len, data.mutableBytes);
    const uint8_t *bytes = data.bytes;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    int64_t pts90 = pts.timescale > 0 ? (int64_t)(pts.value * 90000.0 / pts.timescale) : 0;

    // 判断码流封装：Annex-B 起始码 或 AVCC 长度前缀。
    BOOL annexB = (len >= 3 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 1) ||
                  (len >= 4 && bytes[0] == 0 && bytes[1] == 0 && bytes[2] == 0 && bytes[3] == 1);

    if (annexB) {
        NSArray<NSData *> *nals = SplitAnnexB(bytes, len);
        for (NSData *nal in nals) [self dispatchNal:nal isSync:isSync pts90:pts90];
    } else {
        NSUInteger off = 0;
        while (off + 4 <= len) {
            uint32_t nalLen = ((uint32_t)bytes[off] << 24) | ((uint32_t)bytes[off + 1] << 16) |
                              ((uint32_t)bytes[off + 2] << 8) | bytes[off + 3];
            off += 4;
            if (nalLen == 0 || off + nalLen > len) break;
            NSData *nal = [data subdataWithRange:NSMakeRange(off, nalLen)];
            off += nalLen;
            [self dispatchNal:nal isSync:isSync pts90:pts90];
        }
    }
}

- (void)dispatchNal:(NSData *)nal isSync:(BOOL)isSync pts90:(int64_t)pts90 {
    if (nal.length == 0) return;
    int nalType = ((const uint8_t *)nal.bytes)[0] & 0x1F;
    if (_diagCount < 12) {
        SBDebug(@"[h264] nal type=%d len=%lu sync=%d", nalType, (unsigned long)nal.length, (int)isSync);
        _diagCount++;
    }
    // H.264 NAL type：7 = SPS，8 = PPS，单独缓存；关键帧时随码流带上 SPS/PPS（in-band），
    // 其余 slice/IDR/AUD… 才上发媒体面。
    if (nalType == 7) {
        self.sps = nal;
        SBDebug(@"[h264] SPS cached len=%lu", (unsigned long)nal.length);
        if (isSync && self.onVideoSample) self.onVideoSample(nal, YES, pts90, _width, _height);
    } else if (nalType == 8) {
        self.pps = nal;
        SBDebug(@"[h264] PPS cached len=%lu", (unsigned long)nal.length);
        if (isSync && self.onVideoSample) self.onVideoSample(nal, YES, pts90, _width, _height);
    } else if (self.onVideoSample) {
        self.onVideoSample(nal, isSync, pts90, _width, _height);
    }
}

- (void)invalidate {
    if (_session) {
        VTCompressionSessionInvalidate(_session);
        CFRelease(_session);
        _session = NULL;
    }
}

@end
