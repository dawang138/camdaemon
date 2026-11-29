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
- (void)handleEncoded:(CMSampleBufferRef)sampleBuffer;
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

        // H.264 NAL type：7 = SPS，8 = PPS，单独缓存；其余（slice/IDR/AUD…）才上发媒体面。
        int nalType = (int)([nal bytes] != NULL ? ((const uint8_t *)[nal bytes])[0] & 0x1F : 0);
        if (nalType == 7) {
            self.sps = nal;
        } else if (nalType == 8) {
            self.pps = nal;
        } else if (self.onVideoSample) {
            self.onVideoSample(nal, isSync, pts90, _width, _height);
        }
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
