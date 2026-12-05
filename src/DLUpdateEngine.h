#import <Cocoa/Cocoa.h>

typedef NS_ENUM(NSInteger, DLUpdateSource) {
    DLUpdateSourceUnknown = 0,
    DLUpdateSourceSparkle,
    DLUpdateSourceHomebrew,
    DLUpdateSourceAppStore,
};

@interface DLUpdateItem : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, copy) NSString *path;
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *installedVersion;
@property (nonatomic, copy) NSString *installedBuild;
@property (nonatomic, copy) NSString *availableVersion;
@property (nonatomic, copy) NSString *availableBuild;
@property (nonatomic, copy) NSString *feedURL;
@property (nonatomic, copy) NSString *downloadURL;
@property (nonatomic, copy) NSString *caskName;
@property (nonatomic, assign) NSInteger storeID;
@property (nonatomic, assign) DLUpdateSource source;
@property (nonatomic, copy) NSString *detail;
@property (nonatomic, copy) NSString *groupsText;
@property (nonatomic, assign) BOOL hasUpdate;
@property (nonatomic, assign) BOOL autoInstallable;
@property (nonatomic, assign) BOOL skipped;
@property (nonatomic, assign) BOOL checking;
@property (nonatomic, assign) BOOL installing;
@property (nonatomic, assign) double progress;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, strong) NSImage *icon;

- (NSString *)identifier;
- (NSString *)sourceText;
- (NSString *)versionText;
@end

@interface DLUpdateEngine : NSObject
+ (instancetype)sharedEngine;

@property (nonatomic, readonly) BOOL busy;
@property (nonatomic, copy) void (^onChange)(void);
@property (nonatomic, copy) void (^onLog)(NSString *line);
@property (nonatomic, copy) void (^onItemProgress)(DLUpdateItem *item);
@property (nonatomic, copy) NSString *brewPath;

- (NSArray<DLUpdateItem *> *)snapshotItems;
- (void)reloadItems;
- (void)loadCachedUpdates;
- (void)checkForUpdatesWithCompletion:(void (^)(void))completion;
- (void)installItem:(DLUpdateItem *)item completion:(void (^)(BOOL ok, NSString *message))completion;
- (void)installAllAvailableWithCompletion:(void (^)(NSInteger ok, NSInteger failed))completion;
- (void)setSkipped:(BOOL)skipped forItem:(DLUpdateItem *)item;
- (NSInteger)updateCount;
- (void)logLine:(NSString *)line;
- (NSArray<NSString *> *)recentLogLines:(NSInteger)count;
- (NSString *)logFilePath;

@end
