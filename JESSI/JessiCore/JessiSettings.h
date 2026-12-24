#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface JessiSettings : NSObject

@property (nonatomic, copy) NSString *javaVersion;
@property (nonatomic) NSInteger maxHeapMB;

@property (nonatomic) BOOL txmSupport;

@property (nonatomic) BOOL flagNettyNoNative;
@property (nonatomic) BOOL flagJnaNoSys;
@property (nonatomic) BOOL runInBackground;
@property (nonatomic) BOOL disableSeparateJVMProcessOnTrollStore;

+ (instancetype)shared;
+ (NSArray<NSString *> *)availableJavaVersions;
+ (BOOL)useG1ForJavaVersion:(NSString *)version;
+ (void)setUseG1:(BOOL)useG1 forJavaVersion:(NSString *)version;
- (void)load;
- (void)save;

@property (nonatomic, copy) NSString *launchArguments;
@property (nonatomic, copy) NSString *curseForgeAPIKey;

@end

NS_ASSUME_NONNULL_END
