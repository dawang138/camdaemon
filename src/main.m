#import <Foundation/Foundation.h>
#import <mach-o/dyld.h>
#import <dlfcn.h>
#import <unistd.h>
#import <string.h>
#import <signal.h>

#import "Config.h"
#import "FrameStore.h"
#import "AudioStore.h"
#import "MediaStore.h"
#import "CameraCapture.h"
#import "HttpServer.h"
#import "RtspServer.h"
#import "Logger.h"

static Config       *g_config;
static FrameStore   *g_store;
static AudioStore   *g_audioStore;
static MediaStore   *g_mediaStore;
static CameraCapture *g_capture;
static HttpServer    *g_http;
static RtspServer   *g_rtsp;
static BOOL          g_inited = NO;

// dylib 被 ElleKit 注入 SpringBoard 后由构造函数入口装配，无需 main/RunLoop。
// 同一进程内 constructor 可能被加载通道重复调用，防重入：第二次直接返回。
__attribute__((constructor))
static void CamDaemonSBInit(void) {
    // 关键：HTTP 线程往已断开/重置的 socket 写数据时，内核默认向进程投递 SIGPIPE，
    // 默认动作是直接终止整个 SpringBoard（表现为短暂黑屏又亮屏、无崩溃栈、无 jetsam）。
    // 进程级忽略 SIGPIPE，send 失败仅返回 EPIPE，由各写循环自行断开退出。
    signal(SIGPIPE, SIG_IGN);

    Dl_info info;
    dladdr((const void *)&CamDaemonSBInit, &info);
    const char *selfImage = NULL;
    for (uint32_t i = 0; i < _dyld_image_count(); i++) {
        const char *n = _dyld_get_image_name(i);
        if (n && strstr(n, "CamDaemonSB")) { selfImage = n; break; }
    }
    SBDebug(@"[camdaemon] constructor pid=%d selfImage=%s initAddr=%p dli_fname=%s g_initedAddr=%p g_inited=%d",
            getpid(), selfImage ? selfImage : "?", (void *)&CamDaemonSBInit,
            info.dli_fname ? info.dli_fname : "?", (void *)&g_inited, (int)g_inited);

    if (g_inited) return;
    g_inited = YES;
    @autoreleasepool {
        NSBundle *mainBundle = [NSBundle mainBundle];
        SBDebug(@"[camdaemon] tweak loaded: bundlePath=%@ bundleID=%@",
              mainBundle.bundlePath, mainBundle.bundleIdentifier);

        g_config = [Config defaultConfig];
        g_store = [[FrameStore alloc] init];
        g_audioStore = [[AudioStore alloc] init];
        g_mediaStore = [[MediaStore alloc] init];
        g_capture = [[CameraCapture alloc] initWithConfig:g_config store:g_store
                                                audioStore:g_audioStore mediaStore:g_mediaStore];
        g_http = [[HttpServer alloc] initWithConfig:g_config store:g_store audioStore:g_audioStore];
        g_rtsp = [[RtspServer alloc] initWithConfig:g_config mediaStore:g_mediaStore];
        g_http.runningCheck = ^BOOL { return g_capture.isRunning; };
        g_http.frameAgeCheck = ^NSTimeInterval { return g_capture.frameAge; };
        g_http.audioOnSetter = ^(BOOL on) { [g_capture setAudioOn:on]; };
        g_http.qualitySetter = ^(NSString *q) { [g_capture setQuality:q]; };
        g_http.zoomSetter = ^(CGFloat z) { [g_capture setZoomFactor:z]; };
        g_http.bitrateSetter = ^(int b) { [g_capture setBitrate:b]; };
        g_http.resumeSetter = ^{ [g_capture resumeFromOccupied]; };
        g_http.zoomRead = ^CGFloat { return g_capture.currentZoomFactor; };
        g_http.maxZoomRead = ^CGFloat { return g_capture.maxZoomFactor; };
        g_http.captureFpsRead = ^double { return g_capture.captureFps; };
        g_http.encodeFpsRead = ^double { return g_capture.encodeFps; };
        g_http.encodeAvgMsRead = ^double { return g_capture.encodeAvgMs; };
        g_http.encodeMaxMsRead = ^double { return g_capture.encodeMaxMs; };
        g_http.occupiedRead = ^BOOL { return g_capture.isOccupied; };

        NSError *err = nil;
        if (![g_capture start:&err]) {
            SBDebug(@"[camdaemon] 采集启动失败: %@", err.localizedDescription);
        }
        if (![g_http start:&err]) {
            SBDebug(@"[camdaemon] HTTP 启动失败: %@", err.localizedDescription);
        }
        if (![g_rtsp start:&err]) {
            SBDebug(@"[camdaemon] RTSP 启动失败: %@", err.localizedDescription);
        }

        SBDebug(@"[camdaemon] 已启动，HTTP %@:%d，RTSP %d%s",
                g_config.listenHost, g_config.listenPort, g_config.rtspPort, g_config.rtspPath.UTF8String);
    }
}
