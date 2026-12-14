#ifndef SC_COMMON_H
#define SC_COMMON_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <VideoToolbox/VideoToolbox.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreImage/CoreImage.h>
#import <QuartzCore/QuartzCore.h>

#ifndef SC_VERSION
#define SC_VERSION "1.0.0"
#endif

#define SC_LOG(fmt, ...) NSLog((@"[SYSCAN] " fmt), ##__VA_ARGS__)

#ifdef DEBUG
#define SC_TRACE(fmt, ...) SC_LOG(fmt, ##__VA_ARGS__)
#else
#define SC_TRACE(fmt, ...) do {} while (0)
#endif

#define SC_PREFS_PATH @"/var/mobile/Library/Preferences/com.douyin.stream.plist"
#define SC_NOTIFY_RELOAD "com.douyin.stream.reload"
#define SC_NOTIFY_ACTIVE "com.douyin.stream.active"

/* 原版 sy can 使用的设备侧监听端口 */
#define SC_DEFAULT_PORT 28765
#define SC_USB_MAGIC "VCU1"
#define SC_HEADER_LEN 24
#define SC_MAX_PAYLOAD (4u * 1024u * 1024u)
#define SC_MAX_CONFIG_PAYLOAD (64u * 1024u)

/* VCU1 包头 type 字段 */
typedef NS_ENUM(uint8_t, SCVcuType) {
    SCVcuTypeVideoConfig = 1,   /* avcC / Annex-B 参数集 */
    SCVcuTypeVideoFrame  = 2,   /* 单个 AVCC access unit */
    SCVcuTypeAudioConfig = 3,   /* AAC AudioSpecificConfig */
    SCVcuTypeAudioFrame  = 4,   /* 单个 AAC raw frame */
    SCVcuTypeBye         = 6,   /* 断开 */
};

typedef NS_ENUM(NSInteger, SCTransport) {
    SCTransportUSB = 0,
    SCTransportRTSP,
    SCTransportFile,
    SCTransportAlbum,
};

static inline uint16_t SCReadBE16(const uint8_t *p) { return (uint16_t)((p[0] << 8) | p[1]); }
static inline uint32_t SCReadBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}
static inline uint64_t SCReadBE64(const uint8_t *p) {
    return ((uint64_t)SCReadBE32(p) << 32) | SCReadBE32(p + 4);
}

#endif
