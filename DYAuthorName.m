// DYAuthorName.m
// 配套 DYins 使用的小 dylib：保存视频到相册时，把原始文件名设置成
// “抖音号: xxx · 抖音用户: xxx · 发布时间: yyyy-MM-dd HH:mm:ss.mp4”
// iOS 相册上滑查看信息时，日期下方那一行显示的就是原始文件名。
//
// 作者信息来源（按优先级）：
//   1. 保存瞬间从当前页面控制器上取 currentAwemeModel / awemeModel 等模型；
//   2. 最近 5 分钟内解析接口返回的单条作品 JSON（author + create_time）。
// 只处理视频资源，不改视频内容、不改画质、不改相册日期。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <objc/runtime.h>
#import <dlfcn.h>

static NSString * const kLogPrefix = @"[DYAuthorName]";

#pragma mark - 最近一次单条作品信息

static NSDictionary *gLatestInfo = nil;   // @{nickname, douyinID, publishDate}
static NSDate *gLatestInfoAt = nil;
static dispatch_queue_t gInfoQueue = nil;

static void DYANSetLatestInfo(NSDictionary *info) {
    if (!info) return;
    dispatch_async(gInfoQueue, ^{
        gLatestInfo = [info copy];
        gLatestInfoAt = [NSDate date];
        NSLog(@"%@ 捕获到作品信息: %@", kLogPrefix, gLatestInfo);
    });
}

static NSDictionary *DYANLatestInfoIfFresh(void) {
    __block NSDictionary *info = nil;
    dispatch_sync(gInfoQueue, ^{
        if (gLatestInfo && gLatestInfoAt &&
            [[NSDate date] timeIntervalSinceDate:gLatestInfoAt] < 300) {
            info = gLatestInfo;
        }
    });
    return info;
}

#pragma mark - 通用取值

static id DYANSafeValue(id obj, NSString *key) {
    if (!obj || !key) return nil;
    @try {
        if ([obj isKindOfClass:[NSDictionary class]]) {
            return [(NSDictionary *)obj objectForKey:key];
        }
        SEL sel = NSSelectorFromString(key);
        if ([obj respondsToSelector:sel]) {
            return [obj valueForKey:key];
        }
    } @catch (__unused NSException *e) {
    }
    return nil;
}

static NSString *DYANStringValue(id obj, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id v = DYANSafeValue(obj, key);
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) {
            return v;
        }
        if ([v isKindOfClass:[NSNumber class]]) {
            return [(NSNumber *)v stringValue];
        }
    }
    return nil;
}

static NSDate *DYANDateValue(id obj, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id v = DYANSafeValue(obj, key);
        if ([v isKindOfClass:[NSDate class]]) return v;
        double ts = 0;
        if ([v isKindOfClass:[NSNumber class]]) ts = [(NSNumber *)v doubleValue];
        if ([v isKindOfClass:[NSString class]]) ts = [(NSString *)v doubleValue];
        if (ts > 0) {
            if (ts > 1e12) ts /= 1000.0; // 毫秒时间戳
            if (ts > 946684800 && ts < 4102444800) { // 2000 ~ 2100 年
                return [NSDate dateWithTimeIntervalSince1970:ts];
            }
        }
    }
    return nil;
}

// 从一个作品模型 / 作品字典里提取 @{nickname, douyinID, publishDate}，取不到返回 nil
static NSDictionary *DYANInfoFromAwemeObject(id aweme) {
    if (!aweme) return nil;
    id author = DYANSafeValue(aweme, @"author");
    if (!author) author = DYANSafeValue(aweme, @"authorInfo");
    if (!author) return nil;

    NSString *nickname = DYANStringValue(author, @[@"nickname", @"nickName", @"name"]);
    // 截图里的抖音号是纯数字，优先 short_id / unique_id
    NSString *douyinID = DYANStringValue(author, @[@"unique_id", @"uniqueID", @"uniqueId",
                                                   @"short_id", @"shortID", @"shortId",
                                                   @"uid", @"author_id", @"id"]);
    NSDate *publishDate = DYANDateValue(aweme, @[@"create_time", @"createTime",
                                                 @"publish_time", @"publishTime",
                                                 @"createTimestamp", @"timestamp"]);
    if (!nickname && !douyinID) return nil;
    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    if (nickname) info[@"nickname"] = nickname;
    if (douyinID) info[@"douyinID"] = douyinID;
    if (publishDate) info[@"publishDate"] = publishDate;
    return info;
}

#pragma mark - 来源 1：当前页面模型

static void DYANCollectViewControllers(UIViewController *vc, NSMutableArray *out, NSInteger depth) {
    if (!vc || depth > 8 || out.count > 200) return;
    [out addObject:vc];
    for (UIViewController *child in vc.childViewControllers) {
        DYANCollectViewControllers(child, out, depth + 1);
    }
    if (vc.presentedViewController) {
        DYANCollectViewControllers(vc.presentedViewController, out, depth + 1);
    }
    if ([vc isKindOfClass:[UINavigationController class]]) {
        for (UIViewController *child in [(UINavigationController *)vc viewControllers]) {
            DYANCollectViewControllers(child, out, depth + 1);
        }
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        for (UIViewController *child in [(UITabBarController *)vc viewControllers]) {
            DYANCollectViewControllers(child, out, depth + 1);
        }
    }
}

static NSDictionary *DYANInfoFromCurrentPage(void) {
    if (![NSThread isMainThread]) return nil;
    @try {
        NSMutableArray *vcs = [NSMutableArray array];
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            DYANCollectViewControllers(window.rootViewController, vcs, 0);
        }
        NSArray<NSString *> *modelKeys = @[@"currentVisibleAwemeModel", @"currentAwemeModel",
                                           @"currentAweme", @"awemeModel", @"currentModel"];
        // 先找“当前”模型，再找普通 awemeModel，尽量避免拿到预加载的下一条
        for (NSString *key in modelKeys) {
            for (UIViewController *vc in vcs) {
                id model = DYANSafeValue(vc, key);
                NSDictionary *info = DYANInfoFromAwemeObject(model);
                if (info) {
                    NSLog(@"%@ 从页面模型 %@ 取得作者信息: %@", kLogPrefix, key, info);
                    return info;
                }
            }
        }
    } @catch (__unused NSException *e) {
    }
    return nil;
}

#pragma mark - 来源 2：单条作品 JSON

static void DYANScanJSON(id node, NSMutableArray *found, NSInteger depth, NSInteger *budget) {
    if (!node || depth > 10 || *budget <= 0 || found.count > 1) return;
    (*budget)--;
    if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *info = DYANInfoFromAwemeObject(node);
        if (info && info[@"publishDate"]) {
            [found addObject:info];
            if (found.count > 1) return;
        }
        for (id value in [(NSDictionary *)node allValues]) {
            DYANScanJSON(value, found, depth + 1, budget);
            if (found.count > 1) return;
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) {
            DYANScanJSON(value, found, depth + 1, budget);
            if (found.count > 1) return;
        }
    }
}

static id (*orig_JSONObjectWithData)(id, SEL, NSData *, NSJSONReadingOptions, NSError **);
static id hooked_JSONObjectWithData(id self, SEL _cmd, NSData *data,
                                    NSJSONReadingOptions opt, NSError **error) {
    id result = orig_JSONObjectWithData(self, _cmd, data, opt, error);
    @try {
        // 只扫可能包含单条作品的响应；信息流里有多条作品时直接放弃，避免张冠李戴
        if (result && data.length > 0 && data.length < 8 * 1024 * 1024) {
            NSString *head = [[NSString alloc] initWithData:
                              [data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)65536))]
                                                   encoding:NSUTF8StringEncoding];
            if ([head containsString:@"create_time"] && [head containsString:@"author"]) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    NSMutableArray *found = [NSMutableArray array];
                    NSInteger budget = 20000;
                    DYANScanJSON(result, found, 0, &budget);
                    if (found.count == 1) {
                        DYANSetLatestInfo(found.firstObject);
                    }
                });
            }
        }
    } @catch (__unused NSException *e) {
    }
    return result;
}

#pragma mark - 文件名

static NSString *DYANSanitized(NSString *s) {
    if (!s) return @"";
    NSMutableCharacterSet *bad = [NSMutableCharacterSet characterSetWithCharactersInString:@"/\\:*?\"<>|\n\r\t"];
    // 注意：截图里的文件名包含冒号和空格，相册原始文件名允许保留冒号；
    // 这里只去掉真正会出问题的斜杠和换行，冒号在下面拼格式时单独加。
    [bad removeCharactersInString:@":"];
    return [[s componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@" "];
}

static NSString *DYANFilenameForInfo(NSDictionary *info, NSString *extension) {
    NSString *nickname = DYANSanitized(info[@"nickname"] ?: @"未知作者");
    NSString *douyinID = DYANSanitized(info[@"douyinID"] ?: @"未知");
    NSDate *publishDate = info[@"publishDate"];
    NSString *dateString = @"未知";
    if ([publishDate isKindOfClass:[NSDate class]]) {
        NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
        fmt.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
        fmt.timeZone = [NSTimeZone localTimeZone];
        fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
        dateString = [fmt stringFromDate:publishDate];
    }
    NSString *ext = extension.length ? extension.lowercaseString : @"mp4";
    return [NSString stringWithFormat:@"抖音号: %@ · 抖音用户: %@ · 发布时间: %@.%@",
            douyinID, nickname, dateString, ext];
}

static NSDictionary *DYANCurrentInfo(void) {
    NSDictionary *info = DYANInfoFromCurrentPage();
    if (info) return info;
    return DYANLatestInfoIfFresh();
}

#pragma mark - Hook 相册保存

static void (*orig_addResourceFileURL)(id, SEL, PHAssetResourceType, NSURL *, PHAssetResourceCreationOptions *);
static void hooked_addResourceFileURL(id self, SEL _cmd, PHAssetResourceType type,
                                      NSURL *fileURL, PHAssetResourceCreationOptions *options) {
    @try {
        if (type == PHAssetResourceTypeVideo || type == PHAssetResourceTypeFullSizeVideo) {
            NSDictionary *info = DYANCurrentInfo();
            if (info) {
                if (!options) options = [[PHAssetResourceCreationOptions alloc] init];
                NSString *name = DYANFilenameForInfo(info, fileURL.pathExtension);
                options.originalFilename = name;
                NSLog(@"%@ 设置相册原始文件名: %@", kLogPrefix, name);
            } else {
                NSLog(@"%@ 保存视频时未取得作者信息，文件名保持原样", kLogPrefix);
            }
        }
    } @catch (__unused NSException *e) {
    }
    orig_addResourceFileURL(self, _cmd, type, fileURL, options);
}

static void (*orig_addResourceData)(id, SEL, PHAssetResourceType, NSData *, PHAssetResourceCreationOptions *);
static void hooked_addResourceData(id self, SEL _cmd, PHAssetResourceType type,
                                   NSData *data, PHAssetResourceCreationOptions *options) {
    @try {
        if (type == PHAssetResourceTypeVideo || type == PHAssetResourceTypeFullSizeVideo) {
            NSDictionary *info = DYANCurrentInfo();
            if (info) {
                if (!options) options = [[PHAssetResourceCreationOptions alloc] init];
                NSString *name = DYANFilenameForInfo(info, @"mp4");
                options.originalFilename = name;
                NSLog(@"%@ 设置相册原始文件名(data): %@", kLogPrefix, name);
            }
        }
    } @catch (__unused NSException *e) {
    }
    orig_addResourceData(self, _cmd, type, data, options);
}

// creationRequestForAssetFromVideoAtFileURL: 内部添加资源时不一定走上面的方法，
// 所以拦截它，改成手动创建请求并带上文件名。
static id (*orig_creationRequestFromVideo)(id, SEL, NSURL *);
static id hooked_creationRequestFromVideo(id self, SEL _cmd, NSURL *fileURL) {
    @try {
        NSDictionary *info = DYANCurrentInfo();
        if (info && fileURL && orig_addResourceFileURL) {
            PHAssetCreationRequest *request = [PHAssetCreationRequest creationRequestForAsset];
            PHAssetResourceCreationOptions *options = [[PHAssetResourceCreationOptions alloc] init];
            NSString *name = DYANFilenameForInfo(info, fileURL.pathExtension);
            options.originalFilename = name;
            // 直接调用原始实现，避免和上面的 Hook 重复处理
            orig_addResourceFileURL(request, @selector(addResourceWithType:fileURL:options:),
                                    PHAssetResourceTypeVideo, fileURL, options);
            NSLog(@"%@ 通过 creationRequest 设置原始文件名: %@", kLogPrefix, name);
            return request;
        }
    } @catch (__unused NSException *e) {
    }
    return orig_creationRequestFromVideo(self, _cmd, fileURL);
}

#pragma mark - 安装 Hook

static BOOL DYANSwizzle(Class cls, SEL sel, IMP newIMP, IMP *origIMP) {
    if (!cls) return NO;
    Method method = class_getInstanceMethod(cls, sel);
    if (!method) method = class_getClassMethod(cls, sel);
    if (!method) {
        NSLog(@"%@ 找不到方法 %@.%@", kLogPrefix, NSStringFromClass(cls), NSStringFromSelector(sel));
        return NO;
    }
    *origIMP = method_getImplementation(method);
    method_setImplementation(method, newIMP);
    return YES;
}

static void DYANInstallHooks(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        dlopen("/System/Library/Frameworks/Photos.framework/Photos", RTLD_NOW);

        DYANSwizzle([NSJSONSerialization class],
                    @selector(JSONObjectWithData:options:error:),
                    (IMP)hooked_JSONObjectWithData,
                    (IMP *)&orig_JSONObjectWithData);

        DYANSwizzle([PHAssetCreationRequest class],
                    @selector(addResourceWithType:fileURL:options:),
                    (IMP)hooked_addResourceFileURL,
                    (IMP *)&orig_addResourceFileURL);

        DYANSwizzle([PHAssetCreationRequest class],
                    @selector(addResourceWithType:data:options:),
                    (IMP)hooked_addResourceData,
                    (IMP *)&orig_addResourceData);

        DYANSwizzle([PHAssetCreationRequest class],
                    @selector(creationRequestForAssetFromVideoAtFileURL:),
                    (IMP)hooked_creationRequestFromVideo,
                    (IMP *)&orig_creationRequestFromVideo);

        NSLog(@"%@ Hook 已安装，抖音版本信息: %@", kLogPrefix,
              [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
    });
}

__attribute__((constructor))
static void DYANConstructor(void) {
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    if (![bundleID hasPrefix:@"com.ss.iphone.ugc.Aweme"]) {
        return; // 只在抖音里生效
    }
    gInfoQueue = dispatch_queue_create("com.dyan.authorname.info", DISPATCH_QUEUE_SERIAL);
    // 等 DYins 和抖音自身初始化一会儿再装 Hook，降低冲突概率
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        DYANInstallHooks();
    });
}
