#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class Config;
@class FrameStore;
@class AudioStore;
@class MediaStore;

/// 后置摄像头采集会话：AVFoundation 出帧，H.264/AAC 编码写入 MediaStore；
/// JPEG 快照写入 FrameStore，音频 PCM 写入 AudioStore（兼容旧 /audio）。
@interface CameraCapture : NSObject

- (instancetype)initWithConfig:(Config *)config
                          store:(FrameStore *)store
                     audioStore:(AudioStore *)audioStore
                    mediaStore:(MediaStore *)mediaStore;

/// 启动采集会话。成功返回 YES；失败通过 error 带出原因。
- (BOOL)start:(NSError **)error;
- (void)stop;
- (BOOL)isRunning;

/// 最近一帧的单调时钟龄（秒）；无帧返回巨大值。
- (NSTimeInterval)frameAge;
/// 是否陈旧（在跑但超过阈值无新帧）。
- (BOOL)isStale;

/// 运行时切换麦克风音频开关：持久化配置并重建会话挂/卸麦克风输入。
- (void)setAudioOn:(BOOL)on;
/// 运行时切换采集分辨率档位（480/720/1080/photo），重建会话。
- (void)setQuality:(NSString *)quality;
/// 运行时设置手机端变焦系数（数码裁切），不重建会话。
- (void)setZoomFactor:(CGFloat)zoom;
/// 运行时热切换视频码率（bps），不重建会话、不中断推流；同时持久化。
- (void)setBitrate:(int)bps;
/// 当前变焦系数与设备支持的最大变焦。
- (CGFloat)currentZoomFactor;
- (CGFloat)maxZoomFactor;

/// 分层帧率诊断：采集回调 fps / 实际喂给编码器 fps。
- (double)captureFps;
- (double)encodeFps;
/// 编码单帧耗时（平均/最大，毫秒）。
- (double)encodeAvgMs;
- (double)encodeMaxMs;

/// 后置摄像头是否被系统相机等其他客户端占用（已主动让位、暂停推流）。
- (BOOL)isOccupied;
/// 手动从占位让位态恢复推流（相机已释放后由电脑端触发；占位期间不会自动抢回）。
- (void)resumeFromOccupied;

@end
