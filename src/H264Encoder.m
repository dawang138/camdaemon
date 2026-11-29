#import "H264Encoder.h"
#import <VideoToolbox/VideoToolbox.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import "Logger.h"

@interface H264Encoder () {
    VTCompressionSessionRef _session;
    int _width;
    int _height;
}
@property (nonatomic, copy, nullable) NSData *sps;
@property (nonatomic, copy, nullable) NSData *pps;
@end

static void OutputCallback(void *refCon, void *srcRefCon, OSStatus status,
                           VTEncodeInfoFlags flags, CMSampleBufferRef sampleBuffer) {
    H264Encoder *enc = (__bridge H264Encoder *)refCon;
    if (status != noErr || !sampleBuffer) return;
    [enc handleEncoded:sampleBuffer];
}

@implementation H264Encoder

- (void)dealloc {
    [self invalidate];
}

- (BOOL)configureWithWidth:(int)w height:(int)h fps:(int)fps bitrate:(int)bps
                   profile:(NSString *)profile gop:(int)gop error:(NSError **)err {
    [self invalidate];
    _width = w;
    _height = h;

    VTProfileLevelID profileLevel = [profile isEqualToString:@"main"]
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
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AverageBitRate, @(bps));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_ExpectedFrameRate, @(fps));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_MaxKeyFrameInterval, @(gop));
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_RealTime, kCFBooleanTrue);
    VTSessionSetProperty(_session, kVTCompressionPropertyKey_H264EntropyMode, kVTH264EntropyMode_CAVLC);
    return YES;
}

- (void)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer {
    if (!_session) return;
    CVPixelBufferRef pb = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pb) return;
    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer);
    CMTime dur = CMSampleBufferGetDuration(sampleBuffer);
    VTEncodeInfoFlags flags;
    OSStatus st = VTCompressionSessionEncodeFrame(_session, pb, pts, dur, NULL, NULL, &flags);
    if (st != noErr) SBDebug(@"[h264] encodeFrame st=%d", (int)st);
}

- (void)handleEncoded:(CMSampleBufferRef)sb {
    CMFormatDescriptionRef fd = CMSampleBufferGetFormatDescription(sb);
    if (fd) {
        CFArrayRef spsArr = CMFormatDescriptionGetExtension(fd, kCMFormatDescriptionExtension_SPS);
        CFArrayRef ppsArr = CMFormatDescriptionGetExtension(fd, kCMFormatDescriptionExtension_PPS);
        if (spsArr && CFArrayGetCount(spsArr) > 0) {
            CFDataRef sps = CFArrayGetValueAtIndex(spsArr, 0);
            if (sps) self.sps = (__bridge NSData *)sps;
        }
        if (ppsArr && CFArrayGetCount(ppsArr) > 0) {
            CFDataRef pps = CFArrayGetValueAtIndex(ppsArr, 0);
            if (pps) self.pps = (__bridge NSData *)pps;
        }
    }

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

    NSMutableData *data = [NSMutableData dataWithLength:len];
    CMBlockBufferCopyDataBytes(bb, 0, len, data.mutableBytes);
    const uint8_t *bytes = data.bytes;

    CMTime pts = CMSampleBufferGetPresentationTimeStamp(sb);
    int64_t pts90 = pts.timescale > 0 ? (int64_t)(pts.value * 90000.0 / pts.timescale) : 0;

    NSUInteger off = 0;
    while (off + 4 <= len) {
        uint32_t nalLen = ((uint32_t)bytes[off] << 24) | ((uint32_t)bytes[off + 1] << 16) |
                          ((uint32_t)bytes[off + 2] << 8) | bytes[off + 3];
        off += 4;
        if (nalLen == 0 || off + nalLen > len) break;
        NSData *nal = [data subdataWithRange:NSMakeRange(off, nalLen)];
        off += nalLen;
        if (self.onVideoSample) self.onVideoSample(nal, isSync, pts90, _width, _height);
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
