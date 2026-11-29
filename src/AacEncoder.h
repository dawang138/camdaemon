#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// AudioToolbox 编码 AAC-LC。输入单声道 Float32 PCM，攒满 1024 样本输出一帧 raw AAC（无 ADTS）。
@interface AacEncoder : NSObject

/// 每输出一帧 raw AAC 触发一次；pts 为输出采样率时钟上的样本序号。
@property (nonatomic, copy, nullable) void (^onAudioSample)(NSData *aac, int64_t pts);

- (BOOL)configureWithSrcRate:(int)srcRate
                      dstRate:(int)dstRate
                     channels:(int)ch
                      bitrate:(int)bps
                        error:(NSError **)err;

- (void)encodeFloat:(const float *)samples count:(NSUInteger)count;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
