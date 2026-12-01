#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

@class Config;
@class FrameStore;
@class AudioStore;

/// 内嵌最小 HTTP 服务（零外部依赖，BSD socket）。
/// 端点：/health.json、/capabilities.json、/snapshot.jpg、/stream(MJPEG)、/audio(PCM 分块流)。
@interface HttpServer : NSObject

- (instancetype)initWithConfig:(Config *)config store:(FrameStore *)store audioStore:(AudioStore *)audioStore;
- (BOOL)start:(NSError **)error;
- (void)stop;

/// 回读采集会话是否运行（由 main 注入，避免循环引用）。
@property (nonatomic, copy) BOOL (^runningCheck)(void);
/// 回读最近一帧的单调时钟龄（秒）；无帧返回巨大值。
@property (nonatomic, copy) NSTimeInterval (^frameAgeCheck)(void);
/// 运行时切换麦克风音频开关（由 main 注入到 CameraCapture）。
@property (nonatomic, copy) void (^audioOnSetter)(BOOL on);
/// 运行时切换分辨率档位。
@property (nonatomic, copy) void (^qualitySetter)(NSString *quality);
/// 运行时设置变焦系数。
@property (nonatomic, copy) void (^zoomSetter)(CGFloat zoom);
/// 运行时热切换视频码率（bps），不重建会话。
@property (nonatomic, copy) void (^bitrateSetter)(int bps);
/// 手动从占位让位态恢复推流（相机已释放后由电脑端触发，不自动抢回）。
@property (nonatomic, copy) void (^resumeSetter)(void);
/// 回读当前变焦 / 最大变焦。
@property (nonatomic, copy) CGFloat (^zoomRead)(void);
@property (nonatomic, copy) CGFloat (^maxZoomRead)(void);
/// 分层帧率诊断：采集回调 fps / 编码喂入 fps。
@property (nonatomic, copy) double (^captureFpsRead)(void);
@property (nonatomic, copy) double (^encodeFpsRead)(void);
/// 编码单帧耗时（平均/最大毫秒）。
@property (nonatomic, copy) double (^encodeAvgMsRead)(void);
@property (nonatomic, copy) double (^encodeMaxMsRead)(void);
/// 后置摄像头是否被系统相机占用（已让位、暂停推流）。
@property (nonatomic, copy) BOOL (^occupiedRead)(void);

@end
