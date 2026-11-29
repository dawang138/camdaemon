#import "RtspServer.h"
#import "Config.h"
#import "MediaStore.h"
#import "Logger.h"

#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>
#import <stdlib.h>

#ifndef SO_NOSIGPIPE
#define SO_NOSIGPIPE 1024
#endif
#ifndef MSG_NOSIGNAL
#define MSG_NOSIGNAL 0
#endif

static const int H264_PT = 96;
static const int AAC_PT = 97;
static const int RTP_MTU = 1400;

// 前向声明
@class RtspSession;

@interface RtspServer () {
    Config *_config;
    MediaStore *_mediaStore;
    int _listenFd;
    BOOL _running;
    NSMutableDictionary<NSString *, RtspSession *> *_sessions;
    dispatch_queue_t _queue;
}
- (void)handleConnection:(int)fd peerIp:(NSString *)peerIp;
@end

#pragma mark - RTP 打包辅助

static void writeRtpHeader(uint8_t *h, uint8_t marker, uint8_t pt,
                           uint16_t seq, uint32_t ts, uint32_t ssrc) {
    h[0] = 0x80;                                      // V=2, P=0, X=0, CC=0
    h[1] = (uint8_t)((marker << 7) | (pt & 0x7F));
    h[2] = (uint8_t)(seq >> 8);
    h[3] = (uint8_t)(seq & 0xFF);
    h[4] = (uint8_t)(ts >> 24);
    h[5] = (uint8_t)(ts >> 16);
    h[6] = (uint8_t)(ts >> 8);
    h[7] = (uint8_t)(ts & 0xFF);
    h[8] = (uint8_t)(ssrc >> 24);
    h[9] = (uint8_t)(ssrc >> 16);
    h[10] = (uint8_t)(ssrc >> 8);
    h[11] = (uint8_t)(ssrc & 0xFF);
}

#pragma mark - 会话

@interface RtspSession : NSObject
@end

@interface RtspSession () {
    @public
    NSString *_sessionId;
    NSString *_peerIp;
    Config *_config;
    MediaStore *_mediaStore;
    BOOL _active;

    int _videoSock;
    int _audioSock;
    int _videoClientPort;
    int _audioClientPort;
    int _videoServerPort;
    int _audioServerPort;

    uint32_t _videoSSRC;
    uint32_t _audioSSRC;
    uint16_t _videoSeq;
    uint16_t _audioSeq;

    id _videoObserver;
    id _audioObserver;
}
- (instancetype)initWithSessionId:(NSString *)sid peerIp:(NSString *)peerIp
                            config:(Config *)config mediaStore:(MediaStore *)store;
- (void)setupTrack:(int)trackId clientPort:(int)port;
- (void)startStreaming;
- (void)stopStreaming;
- (void)sendH264Nal:(NSData *)nal isKey:(BOOL)isKey pts:(int64_t)pts;
- (void)sendAac:(NSData *)aac pts:(int64_t)pts;
- (void)sendRtpTrack:(int)track pt:(int)pt marker:(int)marker ts:(int64_t)ts payload:(NSData *)payload;
@end

@implementation RtspSession

- (instancetype)initWithSessionId:(NSString *)sid peerIp:(NSString *)peerIp
                            config:(Config *)config mediaStore:(MediaStore *)store {
    self = [super init];
    if (self) {
        _sessionId = sid;
        _peerIp = peerIp;
        _config = config;
        _mediaStore = store;
        _videoSock = -1;
        _audioSock = -1;
        _videoClientPort = 0;
        _audioClientPort = 0;
        _videoSSRC = arc4random();
        _audioSSRC = arc4random();
        _videoSeq = 0;
        _audioSeq = 0;
    }
    return self;
}

- (int)createUdpSocket:(int *)serverPort {
    int s = socket(AF_INET, SOCK_DGRAM, 0);
    if (s < 0) return -1;
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_ANY);
    addr.sin_port = htons(0);
    if (bind(s, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(s);
        return -1;
    }
    socklen_t alen = sizeof(addr);
    getsockname(s, (struct sockaddr *)&addr, &alen);
    *serverPort = ntohs(addr.sin_port);
    return s;
}

- (void)setupTrack:(int)trackId clientPort:(int)port {
    if (trackId == 0) {
        if (_videoSock < 0) _videoSock = [self createUdpSocket:&_videoServerPort];
        _videoClientPort = port;
    } else {
        if (_audioSock < 0) _audioSock = [self createUdpSocket:&_audioServerPort];
        _audioClientPort = port;
    }
}

- (void)startStreaming {
    if (_active) return;
    _active = YES;
    // 新会话接入：请求编码器下一帧输出 IDR，缩短等待关键帧的花屏时间。
    [_mediaStore requestKeyFrame];
    __weak __typeof__(self) wself = self;
    if (_videoClientPort > 0) {
        _videoObserver = [_mediaStore addVideoObserver:^(VideoSample *s) {
            __strong __typeof__(wself) ss = wself;
            if (ss) [ss sendH264Nal:s.nal isKey:s.isKey pts:s.pts];
        }];
    }
    if (_audioClientPort > 0) {
        _audioObserver = [_mediaStore addAudioObserver:^(AudioSample *s) {
            __strong __typeof__(wself) ss = wself;
            if (ss) [ss sendAac:s.aac pts:s.pts];
        }];
    }
}

- (void)stopStreaming {
    _active = NO;
    if (_videoObserver) { [_mediaStore removeObserver:_videoObserver]; _videoObserver = nil; }
    if (_audioObserver) { [_mediaStore removeObserver:_audioObserver]; _audioObserver = nil; }
    if (_videoSock >= 0) { close(_videoSock); _videoSock = -1; }
    if (_audioSock >= 0) { close(_audioSock); _audioSock = -1; }
}

- (void)sendRtpTrack:(int)track pt:(int)pt marker:(int)marker ts:(int64_t)ts payload:(NSData *)payload {
    int sock = track == 0 ? _videoSock : _audioSock;
    int port = track == 0 ? _videoClientPort : _audioClientPort;
    uint32_t ssrc = track == 0 ? _videoSSRC : _audioSSRC;
    uint16_t *seqp = track == 0 ? &_videoSeq : &_audioSeq;
    if (sock < 0 || port <= 0) return;

    NSUInteger total = 12 + payload.length;
    NSMutableData *packet = [NSMutableData dataWithLength:total];
    uint8_t *bytes = packet.mutableBytes;
    writeRtpHeader(bytes, (uint8_t)marker, (uint8_t)pt, *seqp, (uint32_t)ts, ssrc);
    if (payload.length) memcpy(bytes + 12, payload.bytes, payload.length);
    (*seqp)++;

    struct sockaddr_in dest;
    memset(&dest, 0, sizeof(dest));
    dest.sin_family = AF_INET;
    dest.sin_port = htons((uint16_t)port);
    inet_pton(AF_INET, _peerIp.UTF8String, &dest.sin_addr);
    sendto(sock, bytes, total, 0, (struct sockaddr *)&dest, sizeof(dest));
}

- (void)sendH264Nal:(NSData *)nal isKey:(BOOL)isKey pts:(int64_t)pts {
    if (nal.length == 0) return;
    const uint8_t *b = nal.bytes;
    NSUInteger len = nal.length;

    if (len <= RTP_MTU - 12) {
        [self sendRtpTrack:0 pt:H264_PT marker:1 ts:pts payload:nal];
        return;
    }

    // FU-A 分片（RFC 6184）
    int maxPayload = RTP_MTU - 12 - 2;
    NSUInteger off = 1;  // 跳过原 NAL 头
    BOOL first = YES;
    while (off < len) {
        NSUInteger chunk = MIN((NSUInteger)maxPayload, len - off);
        BOOL last = (off + chunk >= len);
        uint8_t indicator = (b[0] & 0xE0) | 28;
        uint8_t fuHeader = (b[0] & 0x1F);
        if (first) fuHeader |= 0x80;
        if (last) fuHeader |= 0x40;

        NSMutableData *payload = [NSMutableData data];
        [payload appendBytes:&indicator length:1];
        [payload appendBytes:&fuHeader length:1];
        [payload appendBytes:b + off length:chunk];
        [self sendRtpTrack:0 pt:H264_PT marker:(last ? 1 : 0) ts:pts payload:payload];
        off += chunk;
        first = NO;
    }
}

- (void)sendAac:(NSData *)aac pts:(int64_t)pts {
    if (aac.length == 0) return;
    // RFC 3640：AU-headers-length(16bit) + AU-header(16bit) + AU-data
    uint16_t auSize = (uint16_t)MIN(aac.length, 0x1FFF);
    uint16_t auHeader = (uint16_t)((auSize << 3) & 0xFFF8);  // index=0
    uint16_t auHeadersLen = 16;

    NSMutableData *payload = [NSMutableData data];
    uint16_t hl = htons(auHeadersLen);
    uint16_t ah = htons(auHeader);
    [payload appendBytes:&hl length:2];
    [payload appendBytes:&ah length:2];
    [payload appendData:aac];
    [self sendRtpTrack:1 pt:AAC_PT marker:1 ts:pts payload:payload];
}

@end

#pragma mark - RTSP 服务

@implementation RtspServer

- (instancetype)initWithConfig:(Config *)config mediaStore:(MediaStore *)mediaStore {
    self = [super init];
    if (self) {
        _config = config;
        _mediaStore = mediaStore;
        _sessions = [NSMutableDictionary dictionary];
        _queue = dispatch_queue_create("com.local.camdaemon.rtsp", DISPATCH_QUEUE_SERIAL);
        _listenFd = -1;
    }
    return self;
}

- (BOOL)start:(NSError **)error {
    _listenFd = socket(AF_INET, SOCK_STREAM, 0);
    if (_listenFd < 0) {
        if (error) *error = [NSError errorWithDomain:@"RtspServer" code:10 userInfo:@{NSLocalizedDescriptionKey: @"socket 创建失败"}];
        return NO;
    }
    int yes = 1;
    setsockopt(_listenFd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)_config.rtspPort);
    addr.sin_addr.s_addr = htonl(INADDR_ANY);

    if (bind(_listenFd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        if (error) *error = [NSError errorWithDomain:@"RtspServer" code:11 userInfo:@{NSLocalizedDescriptionKey: @"bind 失败"}];
        close(_listenFd); _listenFd = -1;
        return NO;
    }
    if (listen(_listenFd, 16) < 0) {
        if (error) *error = [NSError errorWithDomain:@"RtspServer" code:12 userInfo:@{NSLocalizedDescriptionKey: @"listen 失败"}];
        close(_listenFd); _listenFd = -1;
        return NO;
    }

    _running = YES;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [self acceptLoop];
    });
    SBDebug(@"[rtsp] 服务监听 %d%s", _config.rtspPort, _config.rtspPath.UTF8String);
    return YES;
}

- (void)stop {
    _running = NO;
    if (_listenFd >= 0) { close(_listenFd); _listenFd = -1; }
    dispatch_sync(_queue, ^{
        for (RtspSession *s in _sessions.allValues) [s stopStreaming];
        [_sessions removeAllObjects];
    });
}

- (void)acceptLoop {
    while (_running) {
        struct sockaddr_in peer;
        socklen_t plen = sizeof(peer);
        int fd = accept(_listenFd, (struct sockaddr *)&peer, &plen);
        if (fd < 0) {
            if (errno == EINTR) continue;
            break;
        }
        int nosig = 1;
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));
        NSString *peerIp = [NSString stringWithUTF8String:inet_ntoa(peer.sin_addr)];
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            [self handleConnection:fd peerIp:peerIp];
        });
    }
}

#pragma mark - 信令处理

- (void)handleConnection:(int)fd peerIp:(NSString *)peerIp {
    NSMutableData *accum = [NSMutableData data];
    NSString *currentSid = nil;
    BOOL teardown = NO;
    NSData *delim = [NSData dataWithBytes:"\r\n\r\n" length:4];
    char buf[8192];
    while (_running) {
        ssize_t n = recv(fd, buf, sizeof(buf), 0);
        if (n <= 0) break;
        [accum appendBytes:buf length:n];

        // 缓冲内可能含多个请求（管线化），循环切出完整请求头逐个处理。
        while (YES) {
            NSRange endR = [accum rangeOfData:delim options:0 range:NSMakeRange(0, accum.length)];
            if (endR.location == NSNotFound) break;
            NSUInteger headerLen = endR.location + 4;
            NSString *header = [[NSString alloc] initWithBytes:accum.bytes length:endR.location
                                                      encoding:NSUTF8StringEncoding];
            [accum replaceBytesInRange:NSMakeRange(0, headerLen) withBytes:NULL length:0];

            NSArray<NSString *> *lines = [header componentsSeparatedByString:@"\r\n"];
            if (lines.count == 0) continue;
            NSArray<NSString *> *first = [lines[0] componentsSeparatedByString:@" "];
            if (first.count < 3) continue;
            NSString *method = first[0];
            NSString *url = first[1];

            NSMutableDictionary *headers = [NSMutableDictionary dictionary];
            for (NSUInteger i = 1; i < lines.count; i++) {
                NSRange c = [lines[i] rangeOfString:@":"];
                if (c.location == NSNotFound) continue;
                NSString *k = [[lines[i] substringToIndex:c.location] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                NSString *v = [[lines[i] substringFromIndex:c.location + 1] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                headers[k.lowercaseString] = v;
            }
            NSString *cseq = headers[@"cseq"] ?: @"0";
            NSString *sessionHeader = headers[@"session"];

            __block RtspSession *session = nil;
            if (sessionHeader.length) {
                dispatch_sync(_queue, ^{ session = _sessions[sessionHeader]; });
            }

            if ([method isEqualToString:@"OPTIONS"]) {
                [self writeResponse:fd cseq:cseq session:sessionHeader body:nil contentType:nil
                    extra:@"Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN\r\n"];
            } else if ([method isEqualToString:@"DESCRIBE"]) {
                NSString *sdp = [self buildSDP];
                [self writeResponse:fd cseq:cseq session:sessionHeader body:sdp contentType:@"application/sdp" extra:nil];
            } else if ([method isEqualToString:@"SETUP"]) {
                int trackId = [self trackIdFromUrl:url];
                int clientPort = [self clientPortFromTransport:headers[@"transport"]];
                if (!session) {
                    NSString *sid = [[NSUUID UUID].UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""];
                    session = [[RtspSession alloc] initWithSessionId:sid peerIp:peerIp config:_config mediaStore:_mediaStore];
                    dispatch_sync(_queue, ^{ _sessions[sid] = session; });
                    sessionHeader = sid;
                }
                [session setupTrack:trackId clientPort:clientPort];
                int serverPort = trackId == 0 ? session->_videoServerPort : session->_audioServerPort;
                NSString *extra = [NSString stringWithFormat:
                    @"Transport: RTP/AVP;unicast;client_port=%d-%d;server_port=%d-%d\r\nSession: %@\r\n",
                    clientPort, clientPort + 1, serverPort, serverPort + 1, sessionHeader];
                [self writeResponse:fd cseq:cseq session:sessionHeader body:nil contentType:nil extra:extra];
            } else if ([method isEqualToString:@"PLAY"]) {
                [session startStreaming];
                [self writeResponse:fd cseq:cseq session:sessionHeader body:nil contentType:nil extra:nil];
            } else if ([method isEqualToString:@"TEARDOWN"]) {
                [session stopStreaming];
                if (sessionHeader) {
                    dispatch_sync(_queue, ^{ [_sessions removeObjectForKey:sessionHeader]; });
                }
                [self writeResponse:fd cseq:cseq session:sessionHeader body:nil contentType:nil extra:nil];
                teardown = YES;
            } else {
                [self writeResponse:fd cseq:cseq session:sessionHeader body:nil contentType:nil extra:nil];
            }

            if (sessionHeader.length) currentSid = sessionHeader;
            if (teardown) break;
        }

        if (teardown) break;
    }

    // 连接异常断开：清理尚未 TEARDOWN 的会话，避免僵尸会话占端口。
    if (currentSid.length) {
        dispatch_sync(_queue, ^{
            RtspSession *s = _sessions[currentSid];
            if (s) { [s stopStreaming]; [_sessions removeObjectForKey:currentSid]; }
        });
    }
    close(fd);
}

- (int)trackIdFromUrl:(NSString *)url {
    NSRange r = [url rangeOfString:@"trackID="];
    if (r.location == NSNotFound) return 0;
    NSString *v = [url substringFromIndex:r.location + r.length];
    return v.intValue;
}

- (int)clientPortFromTransport:(NSString *)transport {
    if (transport.length == 0) return 0;
    NSRange r = [transport rangeOfString:@"client_port="];
    if (r.location == NSNotFound) return 0;
    NSString *v = [transport substringFromIndex:r.location + r.length];
    v = [v componentsSeparatedByString:@";"].firstObject;
    v = [v componentsSeparatedByString:@"-"].firstObject;
    return v.intValue;
}

- (NSString *)buildSDP {
    NSString *sps = @"";
    NSString *pps = @"";
    if (_mediaStore.sps) sps = [_mediaStore.sps base64EncodedStringWithOptions:0];
    if (_mediaStore.pps) pps = [_mediaStore.pps base64EncodedStringWithOptions:0];
    NSString *paramSets = (sps.length && pps.length) ? [NSString stringWithFormat:@"%@,%@", sps, pps] : @"";

    // AAC-LC 44100 mono AudioSpecificConfig：objectType=2, freqIndex=4(44100), channelConfig=1(mono) -> 1208
    NSString *aacConfig = @"1208";

    NSMutableString *sdp = [NSMutableString string];
    [sdp appendString:@"v=0\r\n"];
    [sdp appendFormat:@"o=- 0 0 IN IP4 0.0.0.0\r\n"];
    [sdp appendString:@"s=camdaemon\r\n"];
    [sdp appendString:@"t=0 0\r\n"];
    [sdp appendString:@"m=video 0 RTP/AVP 96\r\n"];
    [sdp appendString:@"a=rtpmap:96 H264/90000\r\n"];
    if (paramSets.length) {
        [sdp appendFormat:@"a=fmtp:96 profile-level-id=42e01f; sprop-parameter-sets=%@\r\n", paramSets];
    }
    [sdp appendString:@"a=control:trackID=0\r\n"];
    [sdp appendString:@"m=audio 0 RTP/AVP 97\r\n"];
    [sdp appendFormat:@"a=rtpmap:97 mpeg4-generic/%d/1\r\n", _config.aacSampleRate];
    [sdp appendFormat:@"a=fmtp:97 streamtype=5; profile-level=1; mode=AAC-hbr; sizelength=13; indexlength=3; indexdeltalength=3; config=%@\r\n", aacConfig];
    [sdp appendString:@"a=control:trackID=1\r\n"];
    return sdp;
}

- (void)writeResponse:(int)fd cseq:(NSString *)cseq session:(NSString *)sessionId
                 body:(NSString *)body contentType:(NSString *)contentType extra:(NSString *)extra {
    NSMutableString *head = [NSMutableString string];
    [head appendString:@"RTSP/1.0 200 OK\r\n"];
    [head appendFormat:@"CSeq: %@\r\n", cseq ?: @"0"];
    if (sessionId.length) [head appendFormat:@"Session: %@\r\n", sessionId];
    if (contentType.length) [head appendFormat:@"Content-Type: %@\r\n", contentType];
    if (body.length) [head appendFormat:@"Content-Length: %lu\r\n", (unsigned long)body.length];
    if (extra.length) [head appendString:extra];
    [head appendString:@"\r\n"];

    NSData *headData = [head dataUsingEncoding:NSUTF8StringEncoding];
    send(fd, headData.bytes, headData.length, MSG_NOSIGNAL);
    if (body.length) {
        NSData *bodyData = [body dataUsingEncoding:NSUTF8StringEncoding];
        send(fd, bodyData.bytes, bodyData.length, MSG_NOSIGNAL);
    }
}

@end
