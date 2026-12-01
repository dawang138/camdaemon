#import <Foundation/Foundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>

NS_ASSUME_NONNULL_BEGIN

/// VideoToolbox 硬编 H.264。输出单个 NAL（AVCC 拆分后），SPS/PPS 单独回存。
@interface H264Encoder : NSObject

/// 每交付一个 NAL 触发一次；isKey 表示所属帧是否为 IDR 关键帧；pts 为 90kHz 时钟。
@property (nonatomic, copy, nullable) void (^onVideoSample)(NSData *nal, BOOL isKey, int64_t pts90k, int width, int height);
@property (nonatomic, readonly, nullable) NSData *sps;
@property (nonatomic, readonly, nullable) NSData *pps;

- (BOOL)configureWithWidth:(int)w
                    height:(int)h
                       fps:(int)fps
                   bitrate:(int)bps
                   profile:(NSString *)profile
                       gop:(int)gop
                     error:(NSError **)err;

/// 提交一帧编码；返回 VT 状态码（0 = 成功），供采集层统计连续失败并自愈重建。
- (OSStatus)encodeSampleBuffer:(CMSampleBufferRef)sampleBuffer;
/// 请求下一帧编码为 IDR 关键帧（新会话接入时调用，缩短花屏等待）。
- (void)requestKeyFrame;
/// 运行时热改码率（bps）：不重建编码器、不中断推流，VT 平滑生效；返回状态码。
- (OSStatus)updateBitrate:(int)bps;
- (void)invalidate;

@end

NS_ASSUME_NONNULL_END
