#import <Foundation/Foundation.h>

/// 一帧编码后的视频 NAL（AVCC：长度前缀风格，或单个 NAL）。
@interface VideoSample : NSObject
@property (nonatomic, strong) NSData *nal;
@property (nonatomic, assign) BOOL isKey;
@property (nonatomic, assign) int64_t pts;      // 90kHz 时钟
@property (nonatomic, assign) int width;
@property (nonatomic, assign) int height;
@end

/// 一帧 raw AAC 帧（不含 ADTS）。
@interface AudioSample : NSObject
@property (nonatomic, strong) NSData *aac;
@property (nonatomic, assign) int64_t pts;      // 音频时钟（aacSampleRate Hz）
@end

NS_ASSUME_NONNULL_BEGIN

/// 编码产物缓存 + 观察者分发：
/// - 编码器产出样本时分发给所有活跃观察者（RTSP 会话）；
/// - 同时缓存最新 SPS/PPS 与最近帧，供新加入会话初始化。
@interface MediaStore : NSObject

@property (nonatomic, strong, nullable) NSData *sps;
@property (nonatomic, strong, nullable) NSData *pps;

- (void)setVideoSample:(VideoSample *)sample;
- (nullable VideoSample *)latestVideo;
- (void)setAudioSample:(AudioSample *)sample;
- (nullable AudioSample *)latestAudio;

/// 注册观察者；handler 在编码回调线程触发，实现方需自行派发。返回注册令牌。
- (id)addVideoObserver:(void (^)(VideoSample *sample))handler;
- (id)addAudioObserver:(void (^)(AudioSample *sample))handler;
- (void)removeObserver:(id)token;

@end

NS_ASSUME_NONNULL_END
