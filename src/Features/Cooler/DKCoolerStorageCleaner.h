// DKCoolerStorageCleaner.h — M6：退后台沙盒安全保洁与 MMKV 精准裁剪（永久保护草稿/登录态/IM）。

#ifndef DKCoolerStorageCleaner_h
#define DKCoolerStorageCleaner_h

#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

/// 判断给定路径是否命中永久保护白名单（草稿、登录态、IM、dyld、mmkv.default）。
/// 任何清理操作前必须先调用此函数，返回 YES 时严禁触碰。
BOOL DKCoolerIsProtectedPath(NSString *path);

/// 立即在低优先级后台队列执行一次安全保洁，完成后在主线程回调释放字节数与摘要文本。
void DKCoolerRunStorageCleanNow(void (^completion)(unsigned long long freedBytes, NSString *summary));

/// 上次保洁结果摘要（若尚未执行返回简短提示）。
NSString *DKCoolerLastCleanSummary(void);

#ifdef __cplusplus
}
#endif

#endif /* DKCoolerStorageCleaner_h */
