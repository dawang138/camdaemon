#import <Foundation/Foundation.h>

@class Config;
@class MediaStore;

/// 内嵌 RTSP 媒体服务：TCP 信令 + RTP over UDP。
/// 视频 H.264（PT 96, 90kHz），音频 AAC-LC（PT 97, aacSampleRate 时钟）。
@interface RtspServer : NSObject

- (instancetype)initWithConfig:(Config *)config mediaStore:(MediaStore *)mediaStore;
- (BOOL)start:(NSError **)error;
- (void)stop;

@end
