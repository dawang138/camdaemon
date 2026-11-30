#import "AacEncoder.h"
#import <AudioToolbox/AudioToolbox.h>
#import "Logger.h"

#define AAC_FRAME_SAMPLES 1024
#define OUT_CAPACITY 4096

@interface AacEncoder () {
    AudioConverterRef _converter;
    int _srcRate;
    int _dstRate;
    NSMutableData *_pcm;
    NSUInteger _pending;
    int64_t _outCursor;  // 输出采样率(dstRate)时钟上的样本号
}
- (OSStatus)supplyInput:(UInt32 *)ioNumPackets ioData:(AudioBufferList *)ioData;
@end

static OSStatus InputProc(AudioConverterRef converter, UInt32 *ioNumPackets,
                          AudioBufferList *ioData, AudioStreamPacketDescription **outDesc,
                          void *userData) {
    AacEncoder *enc = (__bridge AacEncoder *)userData;
    return [enc supplyInput:ioNumPackets ioData:ioData];
}

@implementation AacEncoder

- (instancetype)init {
    self = [super init];
    if (self) {
        _pcm = [NSMutableData data];
    }
    return self;
}

- (void)dealloc {
    [self invalidate];
}

- (BOOL)configureWithSrcRate:(int)srcRate dstRate:(int)dstRate channels:(int)ch
                    bitrate:(int)bps error:(NSError **)err {
    [self invalidate];
    _srcRate = srcRate > 0 ? srcRate : dstRate;
    _dstRate = dstRate;

    AudioStreamBasicDescription inDesc = {0};
    inDesc.mFormatID = kAudioFormatLinearPCM;
    inDesc.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    inDesc.mBitsPerChannel = 32;
    inDesc.mSampleRate = _srcRate;
    inDesc.mChannelsPerFrame = 1;
    inDesc.mFramesPerPacket = 1;
    inDesc.mBytesPerFrame = 4;
    inDesc.mBytesPerPacket = 4;

    AudioStreamBasicDescription outDesc = {0};
    outDesc.mFormatID = kAudioFormatMPEG4AAC;
    outDesc.mFormatFlags = 2;  // kMPEG4AAC_LC
    outDesc.mSampleRate = _dstRate;
    outDesc.mChannelsPerFrame = 1;
    outDesc.mFramesPerPacket = AAC_FRAME_SAMPLES;

    OSStatus st = AudioConverterNew(&inDesc, &outDesc, &_converter);
    if (st != noErr) {
        SBDebug(@"[aac] converter new failed st=%d", (int)st);
        if (err) *err = [NSError errorWithDomain:@"AacEncoder" code:(int)st
            userInfo:@{NSLocalizedDescriptionKey: @"AudioConverterNew 失败"}];
        return NO;
    }
    AudioConverterSetProperty(_converter, kAudioConverterEncodeBitRate, sizeof(bps), &bps);
    return YES;
}

- (void)encodeFloat:(const float *)samples count:(NSUInteger)count {
    if (!_converter || count == 0) return;
    [_pcm appendBytes:samples length:count * sizeof(float)];
    _pending += count;
    while (_pending >= AAC_FRAME_SAMPLES) {
        [self convertOneFrame];
    }
}

- (OSStatus)supplyInput:(UInt32 *)ioNumPackets ioData:(AudioBufferList *)ioData {
    NSUInteger requested = *ioNumPackets;
    NSUInteger take = MIN(requested, _pending);
    ioData->mNumberBuffers = 1;
    if (take == 0) {
        *ioNumPackets = 0;
        ioData->mBuffers[0].mData = NULL;
        ioData->mBuffers[0].mDataByteSize = 0;
        return noErr;
    }

    const float *buf = _pcm.bytes;
    ioData->mBuffers[0].mNumberChannels = 1;
    ioData->mBuffers[0].mData = (void *)buf;
    ioData->mBuffers[0].mDataByteSize = take * sizeof(float);
    *ioNumPackets = (UInt32)take;

    NSUInteger remaining = _pending - take;
    memmove(_pcm.mutableBytes, buf + take, remaining * sizeof(float));
    _pcm.length = remaining * sizeof(float);
    _pending = remaining;
    return noErr;
}

- (void)convertOneFrame {
    UInt8 outBuf[OUT_CAPACITY];
    AudioBufferList outAb = {0};
    outAb.mNumberBuffers = 1;
    outAb.mBuffers[0].mNumberChannels = 1;
    outAb.mBuffers[0].mData = outBuf;
    outAb.mBuffers[0].mDataByteSize = OUT_CAPACITY;

    UInt32 outPackets = 1;
    AudioStreamPacketDescription pktDesc;
    int64_t framePts = _outCursor;  // 本帧起始样本号（输出率时钟）
    OSStatus st = AudioConverterFillComplexBuffer(_converter, InputProc, (__bridge void *)self,
                                                  &outPackets, &outAb, &pktDesc);
    if (st != noErr) {
        SBDebug(@"[aac] fillBuffer st=%d", (int)st);
        return;
    }
    if (outAb.mBuffers[0].mDataByteSize == 0) return;
    NSData *aac = [NSData dataWithBytes:outBuf length:outAb.mBuffers[0].mDataByteSize];
    _outCursor += AAC_FRAME_SAMPLES;
    if (self.onAudioSample) self.onAudioSample(aac, framePts);
}

- (void)invalidate {
    if (_converter) {
        AudioConverterDispose(_converter);
        _converter = NULL;
    }
    _pcm.length = 0;
    _pending = 0;
    _outCursor = 0;
}

@end
