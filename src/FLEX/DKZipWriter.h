// DKZipWriter.h — 调试导出用无损 ZIP 写入器（zlib CRC32，支持 ZIP64 条目计数）。

#ifndef DKZipWriter_h
#define DKZipWriter_h

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^DKZipProgressBlock)(CGFloat progress);

@interface DKZipWriter : NSObject

/// 把 files 按 rootDir 的相对路径写入 zipPath（同相对路径只写一次，按条目选择 Deflate 或原样存储，CRC32 校验原文）。
+ (BOOL)createZipAtPath:(NSString *)zipPath
                rootDir:(NSString *)rootDir
                  files:(NSArray<NSString *> *)files
               progress:(DKZipProgressBlock _Nullable)progress
                  error:(NSError **)error;

@end

NS_ASSUME_NONNULL_END

#endif /* DKZipWriter_h */
