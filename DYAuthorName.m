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
static void DYANHandleParseResponseData(NSData *data, NSString *source);

#pragma mark - 最近一次单条作品信息

static NSDictionary *gLatestInfo = nil;   // @{nickname, douyinID, publishDate}
static NSDate *gLatestInfoAt = nil;
static dispatch_queue_t gInfoQueue = nil;

// v3：不再猜“当前页面是哪个视频”，而是把作者信息绑定到具体的作品/下载链接上
static NSMutableDictionary *gInfoByAwemeID = nil;  // aweme_id -> info
static NSMutableDictionary *gInfoByURLPath = nil;  // 视频链接路径 -> info
static NSDictionary *gBoundInfo = nil;             // DYins 保存任务绑定的作品作者
static NSDate *gBoundInfoAt = nil;
static NSString *gBoundAwemeID = nil;
static NSDate *gBoundAwemeIDAt = nil;
static NSMutableDictionary *gInfoByNickname = nil; // 昵称 -> 带抖音号的作者信息
static NSHashTable *gUserModels = nil;             // 见过的作者模型（弱引用）
static NSDictionary *gPanelInfo = nil;             // 解析面板上显示的作者/发布时间
static NSDate *gPanelInfoAt = nil;
static NSDictionary *gPendingInfo = nil;           // 正在下载的视频链接对应的作者
static NSDate *gPendingInfoAt = nil;

static void DYANSetBoundInfo(NSDictionary *info, NSString *source) {
    if (!info) return;
    dispatch_async(gInfoQueue, ^{
        NSMutableDictionary *m = [info mutableCopy];
        m[@"source"] = source;
        gBoundInfo = m;
        gBoundInfoAt = [NSDate date];
        NSLog(@"%@ 绑定作者(%@): %@", kLogPrefix, source, info[@"nickname"]);
    });
}

static void DYANSetPendingInfo(NSDictionary *info, NSString *source) {
    if (!info) return;
    dispatch_async(gInfoQueue, ^{
        NSMutableDictionary *m = [info mutableCopy];
        m[@"source"] = source;
        gPendingInfo = m;
        gPendingInfoAt = [NSDate date];
        NSLog(@"%@ 下载绑定作者(%@): %@", kLogPrefix, source, info[@"nickname"]);
    });
}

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
            [[NSDate date] timeIntervalSinceDate:gLatestInfoAt] < 45) {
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

// 抖音号专用取值：去掉首尾空白和开头的 @，大小写原样保留（一字不差）
static NSString *DYANIDValue(id obj, NSArray<NSString *> *keys) {
    NSString *v = DYANStringValue(obj, keys);
    if (!v) return nil;
    v = [v stringByTrimmingCharactersInSet:
         [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([v hasPrefix:@"@"]) v = [v substringFromIndex:1];
    return v.length ? v : nil;
}

static BOOL DYANIsPureNumericID(NSString *v) {
    if (!v.length) return NO;
    return [v rangeOfCharacterFromSet:
            [[NSCharacterSet decimalDigitCharacterSet] invertedSet]].location == NSNotFound;
}

// 在两个候选抖音号里挑更好的：带字母/下划线等的主页抖音号优先于纯数字内部号；
// 两者同类时保留先到的（来源优先级不变）。纯数字抖音号本身仍可被选中。
static NSString *DYANPickBetterID(NSString *current, NSString *candidate) {
    if (!candidate.length) return current;
    if (candidate.length >= 15 && DYANIsPureNumericID(candidate)) return current;
    if (!current.length) return candidate;
    if (DYANIsPureNumericID(current) && !DYANIsPureNumericID(candidate)) return candidate;
    return current;
}

// 从一个作者对象（AWEUserModel 或 JSON author 字典）里取主页显示的抖音号。
// 字段证据：主页抖音号在 customID / unique_id（SkyTok 注释称 AWEUserModel.customID
// 存 @handle；抖音接口 unique_id 是公开抖音号，未设自定义号时等于 short_id）；
// shortID/short_id、uid 是纯数字内部号，只作兜底。
// 关键：不能「第一个非空就返回」——customID 为空时 uniqueIDForShow/shortID 的纯数字
// 会抢先，英文+数字抖音号就被存成内部数字号。所以先扫全部主页号字段，
// 有带字母的先用带字母的，全是纯数字时才按字段顺序取（此时纯数字就是抖音号本身）。
static NSString *DYANBestIDFromObject(id obj) {
    if (!obj) return nil;
    NSArray<NSString *> *handleKeys = @[@"customID", @"uniqueIDForShow",
                                        @"uniqueID", @"uniqueId", @"unique_id",
                                        @"displayId", @"displayID",
                                        @"douyinID", @"douyin_id", @"douyinId"];
    NSString *numericHandle = nil;
    for (NSString *key in handleKeys) {
        NSString *v = DYANIDValue(obj, @[key]);
        if (!v || (v.length >= 15 && DYANIsPureNumericID(v))) continue;
        if (!DYANIsPureNumericID(v)) return v;
        if (!numericHandle) numericHandle = v;
    }
    if (numericHandle) return numericHandle;
    for (NSString *key in @[@"shortID", @"shortId", @"short_id",
                            @"uid", @"author_id", @"user_id", @"id"]) {
        NSString *v = DYANIDValue(obj, @[key]);
        if (v && !(v.length >= 15 && DYANIsPureNumericID(v))) return v;
    }
    return nil;
}

static NSString *DYANNormalizedNickname(NSString *name) {
    if (!name.length) return nil;
    NSString *n = [name stringByTrimmingCharactersInSet:
                   [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([n hasPrefix:@"@"]) n = [n substringFromIndex:1];
    return n.length ? n : nil;
}

static NSDate *DYANDateValue(id obj, NSArray<NSString *> *keys) {
    for (NSString *key in keys) {
        id v = DYANSafeValue(obj, key);
        if ([v isKindOfClass:[NSDate class]]) return v;
        double ts = 0;
        if ([v isKindOfClass:[NSNumber class]]) ts = [(NSNumber *)v doubleValue];
        if ([v isKindOfClass:[NSString class]]) ts = [(NSString *)v doubleValue];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] >= 10 &&
            [(NSString *)v containsString:@"-"]) {
            NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            fmt.timeZone = [NSTimeZone localTimeZone];
            for (NSString *pattern in @[@"yyyy-MM-dd HH:mm:ss", @"yyyy-MM-dd'T'HH:mm:ss",
                                        @"yyyy-MM-dd HH:mm", @"yyyy-MM-dd"]) {
                fmt.dateFormat = pattern;
                NSDate *d = [fmt dateFromString:[(NSString *)v substringToIndex:
                                                 MIN([(NSString *)v length], pattern.length)]];
                if (d) return d;
            }
        }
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
    if (!author) author = DYANSafeValue(aweme, @"user");

    NSString *nickname = DYANStringValue(author, @[@"nickname", @"nickName", @"nick_name",
                                                   @"name", @"author_name", @"user_name",
                                                   @"username"]);
    NSString *douyinID = DYANBestIDFromObject(author);
    NSDate *publishDate = DYANDateValue(aweme, @[@"create_time", @"createTime",
                                                 @"publish_time", @"publishTime",
                                                 @"create_time_str", @"publish_date",
                                                 @"createTimestamp", @"timestamp", @"time"]);
    if (!nickname) {
        nickname = DYANStringValue(aweme, @[@"author_name", @"nickname", @"nick_name"]);
    }
    // 作品层也可能带抖音号字段；纯数字内部号不能挡住带字母的主页抖音号
    douyinID = DYANPickBetterID(douyinID, DYANBestIDFromObject(aweme));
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
    // 只看导航栈顶和当前选中的标签页，避免拿到被压在下面的旧页面（上一个视频）
    if ([vc isKindOfClass:[UINavigationController class]]) {
        DYANCollectViewControllers([(UINavigationController *)vc topViewController], out, depth + 1);
    }
    if ([vc isKindOfClass:[UITabBarController class]]) {
        DYANCollectViewControllers([(UITabBarController *)vc selectedViewController], out, depth + 1);
    }
}

// 视图在屏幕上的可见程度评分：信息流里上一个/当前/下一个视频的 cell 都在层级里，
// 只有当前这个真正占满屏幕、中心对准屏幕中心。v1 按遍历顺序取第一个，抓到了上一个。
static double DYANVisibilityScore(UIView *view) {
    if (!view || !view.window || view.hidden || view.alpha < 0.05) return -1;
    for (UIView *v = view.superview; v; v = v.superview) {
        if (v.hidden || v.alpha < 0.05) return -1;
    }
    CGRect frame = [view convertRect:view.bounds toView:view.window];
    CGRect windowBounds = view.window.bounds;
    CGRect visible = CGRectIntersection(frame, windowBounds);
    if (CGRectIsNull(visible) || visible.size.width <= 0 || visible.size.height <= 0) return -1;
    double areaRatio = (visible.size.width * visible.size.height) /
                       MAX(1.0, windowBounds.size.width * windowBounds.size.height);
    double dx = CGRectGetMidX(frame) - CGRectGetMidX(windowBounds);
    double dy = CGRectGetMidY(frame) - CGRectGetMidY(windowBounds);
    double centerDistance = sqrt(dx * dx + dy * dy) / MAX(1.0, windowBounds.size.height);
    return areaRatio * 100.0 - centerDistance * 50.0;
}

static void DYANCollectCandidatesFromView(UIView *view, NSMutableArray *candidates,
                                          NSInteger *budget, NSInteger *order) {
    if (!view || *budget <= 0) return;
    (*budget)--;
    (*order)++;
    static NSArray<NSString *> *modelKeys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        modelKeys = @[@"currentVisibleAwemeModel", @"currentAwemeModel",
                      @"currentAweme", @"awemeModel"];
    });
    for (NSString *key in modelKeys) {
        if (![view respondsToSelector:NSSelectorFromString(key)]) continue;
        NSDictionary *info = DYANInfoFromAwemeObject(DYANSafeValue(view, key));
        if (!info) continue;
        double score = DYANVisibilityScore(view);
        if (score < 0) continue;
        [candidates addObject:@{@"info": info, @"score": @(score),
                                @"order": @(*order), @"key": key,
                                @"class": NSStringFromClass([view class])}];
        break;
    }
    for (UIView *subview in view.subviews) {
        DYANCollectCandidatesFromView(subview, candidates, budget, order);
        if (*budget <= 0) return;
    }
}

static NSDictionary *DYANInfoFromCurrentPage(void) {
    if (![NSThread isMainThread]) return nil;
    @try {
        NSMutableArray *candidates = [NSMutableArray array];
        NSInteger budget = 6000;
        NSInteger order = 0;
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            if (window.hidden || window.alpha < 0.05) continue;
            DYANCollectCandidatesFromView(window, candidates, &budget, &order);

            NSMutableArray *vcs = [NSMutableArray array];
            DYANCollectViewControllers(window.rootViewController, vcs, 0);
            for (UIViewController *vc in vcs) {
                if (!vc.isViewLoaded || !vc.view.window) continue;
                double score = DYANVisibilityScore(vc.view);
                if (score < 0) continue;
                for (NSString *key in @[@"currentVisibleAwemeModel", @"currentAwemeModel",
                                        @"currentAweme", @"awemeModel"]) {
                    if (![vc respondsToSelector:NSSelectorFromString(key)]) continue;
                    NSDictionary *info = DYANInfoFromAwemeObject(DYANSafeValue(vc, key));
                    if (!info) continue;
                    [candidates addObject:@{@"info": info, @"score": @(score + 5),
                                            @"order": @(++order), @"key": key,
                                            @"class": NSStringFromClass([vc class])}];
                    break;
                }
            }
        }
        if (candidates.count == 0) return nil;
        [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            double sa = [a[@"score"] doubleValue], sb = [b[@"score"] doubleValue];
            if (fabs(sa - sb) > 0.001) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
            return [a[@"order"] compare:b[@"order"]] == NSOrderedAscending
                       ? NSOrderedDescending : NSOrderedAscending;
        }];
        for (NSDictionary *c in [candidates subarrayWithRange:
                                 NSMakeRange(0, MIN((NSUInteger)5, candidates.count))]) {
            NSLog(@"%@ 候选 score=%.1f %@.%@ 作者=%@",
                  kLogPrefix, [c[@"score"] doubleValue], c[@"class"], c[@"key"],
                  c[@"info"][@"nickname"]);
        }
        NSDictionary *best = candidates.firstObject;
        // 若还有另一个不同作者的候选分数接近，说明分不清当前是哪个，宁可不写也不写错
        for (NSDictionary *c in candidates) {
            if (c == best) continue;
            NSString *other = c[@"info"][@"nickname"];
            if (other && ![other isEqualToString:best[@"info"][@"nickname"]] &&
                [best[@"score"] doubleValue] - [c[@"score"] doubleValue] < 10) {
                NSLog(@"%@ 页面候选分不清 (%@ vs %@)，放弃页面来源",
                      kLogPrefix, best[@"info"][@"nickname"], other);
                return nil;
            }
        }
        NSLog(@"%@ 选中当前视频作者: %@", kLogPrefix, best[@"info"]);
        return best[@"info"];
    } @catch (__unused NSException *e) {
    }
    return nil;
}

#pragma mark - 来源 2：单条作品 JSON

static NSString *DYANURLPathKey(NSString *urlString) {
    if (![urlString isKindOfClass:[NSString class]] || urlString.length == 0) return nil;
    NSURL *url = [NSURL URLWithString:urlString];
    NSString *path = url.path;
    return path.length > 1 ? path : nil;
}

// 把作品字典里的视频链接（play_addr / download_addr 的 url_list）都找出来
static void DYANCollectVideoURLs(id node, NSMutableArray *urls, NSInteger depth) {
    if (!node || depth > 6 || urls.count > 40) return;
    if ([node isKindOfClass:[NSDictionary class]]) {
        for (NSString *key in @[@"play_addr", @"download_addr", @"play_addr_h264",
                                @"play_addr_265", @"play_addr_bytevc1"]) {
            id addr = [(NSDictionary *)node objectForKey:key];
            if ([addr isKindOfClass:[NSDictionary class]]) {
                for (id u in [(NSDictionary *)addr objectForKey:@"url_list"] ?: @[]) {
                    if ([u isKindOfClass:[NSString class]]) [urls addObject:u];
                }
            }
        }
        for (id value in [(NSDictionary *)node allValues]) {
            DYANCollectVideoURLs(value, urls, depth + 1);
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) DYANCollectVideoURLs(value, urls, depth + 1);
    }
}

// 解析接口的返回格式不固定，把字典里所有 http 链接都收进来当视频链接候选
static void DYANCollectAllURLs(id node, NSMutableArray *urls, NSInteger depth) {
    if (!node || depth > 8 || urls.count > 60) return;
    if ([node isKindOfClass:[NSString class]]) {
        if ([(NSString *)node hasPrefix:@"http"]) [urls addObject:node];
    } else if ([node isKindOfClass:[NSDictionary class]]) {
        for (id value in [(NSDictionary *)node allValues]) {
            DYANCollectAllURLs(value, urls, depth + 1);
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) DYANCollectAllURLs(value, urls, depth + 1);
    }
}

static void DYANCacheAweme(id aweme, NSDictionary *info) {
    NSString *awemeID = DYANStringValue(aweme, @[@"aweme_id", @"awemeId"]);
    NSMutableArray *urls = [NSMutableArray array];
    if ([aweme isKindOfClass:[NSDictionary class]]) {
        DYANCollectVideoURLs(aweme, urls, 0);
        DYANCollectAllURLs(aweme, urls, 0);
    }
    if (!awemeID && urls.count == 0) return;
    dispatch_async(gInfoQueue, ^{
        if (info[@"nickname"] && info[@"douyinID"]) {
            // 已缓存带字母的主页抖音号时，不被后来的纯数字内部号覆盖
            NSDictionary *old = gInfoByNickname[info[@"nickname"]];
            if (!old || DYANPickBetterID(old[@"douyinID"], info[@"douyinID"]) == info[@"douyinID"]) {
                gInfoByNickname[info[@"nickname"]] = info;
            }
        }
        if (awemeID) gInfoByAwemeID[awemeID] = info;
        for (NSString *u in urls) {
            NSString *path = DYANURLPathKey(u);
            if (path) {
                gInfoByURLPath[path] = info;
                NSString *file = path.lastPathComponent;
                if (file.length > 8) gInfoByURLPath[file] = info;
            }
        }
        if (gInfoByAwemeID.count > 500) [gInfoByAwemeID removeAllObjects];
        if (gInfoByURLPath.count > 2000) [gInfoByURLPath removeAllObjects];
    });
}

static void DYANScanJSON(id node, NSMutableArray *found, NSInteger depth, NSInteger *budget) {
    if (!node || depth > 10 || *budget <= 0) return;
    (*budget)--;
    if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *info = DYANInfoFromAwemeObject(node);
        if (info) {
            DYANCacheAweme(node, info); // 每条作品都按 aweme_id / 视频链接缓存
            if (info[@"publishDate"]) [found addObject:info];
        }
        for (id value in [(NSDictionary *)node allValues]) {
            DYANScanJSON(value, found, depth + 1, budget);
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) {
            DYANScanJSON(value, found, depth + 1, budget);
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
                              [data subdataWithRange:NSMakeRange(0, MIN(data.length, (NSUInteger)262144))]
                                                   encoding:NSUTF8StringEncoding];
            if (([head containsString:@"create_time"] || [head containsString:@"publish"]) &&
                ([head containsString:@"author"] || [head containsString:@"nickname"])) {
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                    NSMutableArray *found = [NSMutableArray array];
                    NSInteger budget = 60000;
                    DYANScanJSON(result, found, 0, &budget);
                    if (found.count == 1) {
                        DYANSetLatestInfo(found.firstObject);
                    } else if (found.count == 0 && data.length < 1024 * 1024) {
                        // 标准作品结构没命中，可能是解析接口的自定义格式，整包深挖
                        DYANHandleParseResponseData(data, @"解析返回");
                    }
                });
            }
        }
    } @catch (__unused NSException *e) {
    }
    return result;
}

#pragma mark - 解析接口返回的宽容提取

// 任意插件的解析接口返回格式都不一样：在整包 JSON 里深挖昵称/抖音号/发布时间/视频链接
static void DYANDeepExtract(id node, NSMutableDictionary *found, NSMutableArray *urls,
                            NSInteger depth, NSInteger *budget) {
    if (!node || depth > 10 || *budget <= 0) return;
    (*budget)--;
    if ([node isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = node;
        if (!found[@"nickname"]) {
            NSString *v = DYANStringValue(dict, @[@"nickname", @"nick_name", @"author_name",
                                                  @"user_name", @"username"]);
            if (!v && [dict[@"author"] isKindOfClass:[NSString class]]) v = dict[@"author"];
            if (v) found[@"nickname"] = v;
        }
        // 先挖到的纯数字内部号不能挡住后面带字母的主页抖音号
        NSString *betterID = DYANPickBetterID(found[@"douyinID"],
                                              DYANBestIDFromObject(dict));
        if (betterID) found[@"douyinID"] = betterID;
        if (!found[@"publishDate"]) {
            NSDate *d = DYANDateValue(dict, @[@"create_time", @"publish_time", @"publishTime",
                                              @"create_time_str", @"publish_date"]);
            if (d) found[@"publishDate"] = d;
        }
        for (id value in dict.allValues) DYANDeepExtract(value, found, urls, depth + 1, budget);
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id value in (NSArray *)node) DYANDeepExtract(value, found, urls, depth + 1, budget);
    } else if ([node isKindOfClass:[NSString class]] &&
               [(NSString *)node hasPrefix:@"http"] && urls.count < 60) {
        [urls addObject:node];
    }
}

static void DYANHandleParseResponseData(NSData *data, NSString *source) {
    if (!data || data.length == 0 || data.length > 4 * 1024 * 1024) return;
    @try {
        id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if (!json) return;
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        NSMutableArray *urls = [NSMutableArray array];
        NSInteger budget = 40000;
        DYANDeepExtract(json, found, urls, 0, &budget);
        if ((found[@"nickname"] || found[@"douyinID"]) && found[@"publishDate"]) {
            NSLog(@"%@ 解析返回提取作者(%@): %@ urls=%lu", kLogPrefix, source,
                  found[@"nickname"], (unsigned long)urls.count);
            DYANSetBoundInfo(found, source);
            dispatch_async(gInfoQueue, ^{
                if (found[@"nickname"] && found[@"douyinID"]) {
                    NSDictionary *old = gInfoByNickname[found[@"nickname"]];
                    if (!old || DYANPickBetterID(old[@"douyinID"], found[@"douyinID"]) == found[@"douyinID"]) {
                        gInfoByNickname[found[@"nickname"]] = found;
                    }
                }
                for (NSString *u in urls) {
                    NSString *path = DYANURLPathKey(u);
                    if (path) {
                        gInfoByURLPath[path] = found;
                        if (path.lastPathComponent.length > 8) {
                            gInfoByURLPath[path.lastPathComponent] = found;
                        }
                    }
                }
            });
        }
    } @catch (__unused NSException *e) {
    }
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

#pragma mark - 来源 0：绑定 DYins 保存任务 / 下载链接（最可靠）

static void DYANHandleBoundValue(id value, NSString *source) {
    if (!value) return;
    @try {
        if ([value isKindOfClass:[NSString class]]) {
            NSString *s = value;
            if ([s hasPrefix:@"http"]) {
                NSString *path = DYANURLPathKey(s);
                dispatch_async(gInfoQueue, ^{
                    NSDictionary *info = path ? gInfoByURLPath[path] : nil;
                    if (info) {
                        NSMutableDictionary *m = [info mutableCopy];
                        m[@"source"] = source;
                        gPendingInfo = m;
                        gPendingInfoAt = [NSDate date];
                        NSLog(@"%@ 下载链接绑定作者: %@", kLogPrefix, info[@"nickname"]);
                    }
                });
            } else if (s.length >= 15) { // aweme_id 是长数字串
                dispatch_async(gInfoQueue, ^{
                    gBoundAwemeID = s;
                    gBoundAwemeIDAt = [NSDate date];
                    NSLog(@"%@ 绑定 aweme_id: %@", kLogPrefix, s);
                });
            }
            return;
        }
        NSDictionary *info = DYANInfoFromAwemeObject(value);
        if (info) {
            DYANSetBoundInfo(info, source);
            DYANCacheAweme(value, info);
            return;
        }
        NSString *awemeID = DYANStringValue(value, @[@"aweme_id", @"awemeId", @"awemeID"]);
        if (awemeID) DYANHandleBoundValue(awemeID, source);
    } @catch (__unused NSException *e) {
    }
}

static NSMutableSet *gHookedDYinsClasses = nil;

static void DYANHookDYinsClasses(void) {
    NSArray<NSString *> *classNames = @[@"DKMediaSaveTask", @"DKMediaSaveItem",
                                        @"DKMediaCandidate", @"DKMediaDownloader"];
    NSArray<NSString *> *setters = @[@"setAweme:", @"setBoundAweme:", @"setExplicitAweme:",
                                     @"setRawAwemeModel:", @"setAwemeModel:",
                                     @"setAwemeID:", @"setBoundAwemeID:",
                                     @"setPendingDownloadURL:", @"setDownloadURL:"];
    for (NSString *name in classNames) {
        Class cls = NSClassFromString(name);
        if (!cls || [gHookedDYinsClasses containsObject:name]) continue;
        [gHookedDYinsClasses addObject:name];
        for (NSString *setterName in setters) {
            SEL sel = NSSelectorFromString(setterName);
            Method method = class_getInstanceMethod(cls, sel);
            if (!method) continue;
            IMP orig = method_getImplementation(method);
            NSString *source = [NSString stringWithFormat:@"%@.%@", name, setterName];
            IMP newIMP = imp_implementationWithBlock(^(id selfObj, id value) {
                DYANHandleBoundValue(value, source);
                ((void (*)(id, SEL, id))orig)(selfObj, sel, value);
            });
            method_setImplementation(method, newIMP);
            NSLog(@"%@ 已挂钩 %@", kLogPrefix, source);
        }
    }
}

static void DYANRegisterUserModel(id obj) {
    if (!obj) return;
    @synchronized (gUserModels) { [gUserModels addObject:obj]; }
}

static NSMutableSet *gHookedUserClasses = nil;
static void DYANHookUserModelClasses(void) {
    if (!gHookedUserClasses) gHookedUserClasses = [NSMutableSet set];
    NSDictionary *targets = @{
        @"AWEUserModel": @[@"setNickname:", @"setCustomID:", @"setUniqueIDForShow:",
                           @"setDisplayId:", @"setDisplayID:",
                           @"setUniqueID:", @"setUniqueId:",
                           @"setShortID:", @"setShortId:"],
        @"AWEAwemeModel": @[@"setAuthor:"],
    };
    for (NSString *name in targets) {
        Class cls = NSClassFromString(name);
        if (!cls || [gHookedUserClasses containsObject:name]) continue;
        [gHookedUserClasses addObject:name];
        for (NSString *setterName in targets[name]) {
            SEL sel = NSSelectorFromString(setterName);
            Method method = class_getInstanceMethod(cls, sel);
            if (!method) continue;
            IMP orig = method_getImplementation(method);
            BOOL isAuthorSetter = [setterName isEqualToString:@"setAuthor:"];
            IMP newIMP = imp_implementationWithBlock(^(id selfObj, id value) {
                ((void (*)(id, SEL, id))orig)(selfObj, sel, value);
                DYANRegisterUserModel(isAuthorSetter ? value : selfObj);
            });
            method_setImplementation(method, newIMP);
            NSLog(@"%@ 已挂钩 %@.%@", kLogPrefix, name, setterName);
        }
    }
}

static void DYANPollForDYinsClasses(NSInteger attemptsLeft) {
    DYANHookDYinsClasses();
    DYANHookUserModelClasses();
    if (attemptsLeft <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        DYANPollForDYinsClasses(attemptsLeft - 1);
    });
}

// 下载开始时，链接对应的就是正在下载的那个视频，按链接路径查缓存作者
static void DYANHandleDownloadURL(NSURL *url) {
    if (!url) return;
    NSString *path = url.path;
    if (!path) return;
    dispatch_async(gInfoQueue, ^{
        NSDictionary *info = gInfoByURLPath[path] ?: gInfoByURLPath[path.lastPathComponent];
        if (info) {
            NSMutableDictionary *m = [info mutableCopy];
            m[@"source"] = @"下载链接";
            gPendingInfo = m;
            gPendingInfoAt = [NSDate date];
            NSLog(@"%@ 下载链接命中作者: %@", kLogPrefix, info[@"nickname"]);
        }
    });
}

typedef NSURLSessionTask *(*DYANTaskIMP)(id, SEL, id, id);
static DYANTaskIMP orig_downloadTaskWithURL = NULL;
static DYANTaskIMP orig_downloadTaskWithRequest = NULL;
static DYANTaskIMP orig_dataTaskWithURL = NULL;
static DYANTaskIMP orig_dataTaskWithRequest = NULL;

static NSURLSessionTask *hooked_downloadTaskWithURL(id self, SEL _cmd, NSURL *url, id handler) {
    DYANHandleDownloadURL(url);
    return orig_downloadTaskWithURL(self, _cmd, url, handler);
}
static NSURLSessionTask *hooked_downloadTaskWithRequest(id self, SEL _cmd, NSURLRequest *req, id handler) {
    DYANHandleDownloadURL(req.URL);
    return orig_downloadTaskWithRequest(self, _cmd, req, handler);
}
static BOOL DYANIsParseRequestURL(NSURL *url) {
    NSString *s = url.absoluteString ?: @"";
    return [s containsString:@"apikey="] || [s containsString:@"douyin-api"] ||
           [s containsString:@"fetch_one_video"] ||
           ([s containsString:@"url="] && [s containsString:@"douyin"]);
}

static id DYANWrapParseHandler(NSURL *url, id handler) {
    if (!handler || !DYANIsParseRequestURL(url)) return handler;
    void (^origHandler)(NSData *, NSURLResponse *, NSError *) = handler;
    return ^(NSData *data, NSURLResponse *response, NSError *error) {
        if (data && !error) {
            dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
                DYANHandleParseResponseData(data, @"解析接口请求");
            });
        }
        origHandler(data, response, error);
    };
}

static NSURLSessionTask *hooked_dataTaskWithURL(id self, SEL _cmd, NSURL *url, id handler) {
    DYANHandleDownloadURL(url);
    return orig_dataTaskWithURL(self, _cmd, url, DYANWrapParseHandler(url, handler));
}
static NSURLSessionTask *hooked_dataTaskWithRequest(id self, SEL _cmd, NSURLRequest *req, id handler) {
    DYANHandleDownloadURL(req.URL);
    return orig_dataTaskWithRequest(self, _cmd, req, DYANWrapParseHandler(req.URL, handler));
}

// 直接读解析面板上显示的「@昵称 · 发布时间」——这是用户正要保存的那个作品，错不了
static void DYANScanLabels(UIView *view, NSMutableArray *texts, NSInteger *budget) {
    if (!view || *budget <= 0) return;
    (*budget)--;
    if ([view isKindOfClass:[UILabel class]]) {
        NSString *t = [(UILabel *)view text];
        if (t.length > 0) [texts addObject:t];
    }
    for (UIView *sub in view.subviews) DYANScanLabels(sub, texts, budget);
}

static NSDictionary *DYANInfoFromPanel(void) {
    if (![NSThread isMainThread]) return nil;
    @try {
        NSMutableArray *texts = [NSMutableArray array];
        NSInteger budget = 8000;
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            if (!window.hidden) DYANScanLabels(window, texts, &budget);
        }
        static NSRegularExpression *regex = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            regex = [NSRegularExpression regularExpressionWithPattern:
                     @"@(.{1,40}?)\\s*·\\s*(\\d{4}-\\d{2}-\\d{2} \\d{2}:\\d{2}:\\d{2})"
                                                              options:0 error:nil];
        });
        for (NSString *text in texts) {
            NSTextCheckingResult *m = [regex firstMatchInString:text options:0
                                                          range:NSMakeRange(0, text.length)];
            if (!m) continue;
            NSString *nickname = [[text substringWithRange:[m rangeAtIndex:1]]
                                  stringByTrimmingCharactersInSet:
                                  [NSCharacterSet whitespaceCharacterSet]];
            NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
            fmt.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
            fmt.timeZone = [NSTimeZone localTimeZone];
            fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
            NSDate *date = [fmt dateFromString:[text substringWithRange:[m rangeAtIndex:2]]];
            if (nickname.length && date) {
                return @{@"nickname": nickname, @"publishDate": date, @"source": @"解析面板"};
            }
        }
    } @catch (__unused NSException *e) {
    }
    return nil;
}

// 诊断：把作者模型所有像 ID 的字符串字段都列出来，看英文抖音号到底在哪个字段
static NSString *DYANDumpIDCandidates(id user) {
    NSMutableArray *parts = [NSMutableArray array];
    Class cls = [user class];
    while (cls && cls != [NSObject class] && parts.count < 12) {
        unsigned int count = 0;
        objc_property_t *props = class_copyPropertyList(cls, &count);
        for (unsigned int i = 0; i < count && parts.count < 12; i++) {
            NSString *name = @(property_getName(props[i]));
            id v = DYANSafeValue(user, name);
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] >= 4 &&
                [(NSString *)v length] <= 30 &&
                [(NSString *)v rangeOfCharacterFromSet:
                 [[NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-"]
                  invertedSet]].location == NSNotFound) {
                [parts addObject:[NSString stringWithFormat:@"%@=%@", name, v]];
            }
        }
        if (props) free(props);
        unsigned int icount = 0;
        Ivar *ivars = class_copyIvarList(cls, &icount);
        for (unsigned int i = 0; i < icount && parts.count < 12; i++) {
            const char *type = ivar_getTypeEncoding(ivars[i]);
            if (!type || type[0] != '@') continue;
            NSString *name = @(ivar_getName(ivars[i]));
            id v = nil;
            @try { v = object_getIvar(user, ivars[i]); } @catch (__unused NSException *e) {}
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] >= 4 &&
                [(NSString *)v length] <= 30 &&
                [(NSString *)v rangeOfCharacterFromSet:
                 [[NSCharacterSet characterSetWithCharactersInString:
                   @"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-"]
                  invertedSet]].location == NSNotFound) {
                [parts addObject:[NSString stringWithFormat:@"%@=%@", name, v]];
            }
        }
        if (ivars) free(ivars);
        cls = class_getSuperclass(cls);
    }
    return [parts componentsJoinedByString:@"|"];
}

static NSString *DYANIDFromRegistry(NSString *nickname) {
    NSArray *models = nil;
    @synchronized (gUserModels) { models = gUserModels.allObjects; }
    NSString *target = DYANNormalizedNickname(nickname);
    NSString *best = nil;
    for (id user in models) {
        NSString *n = DYANNormalizedNickname(
            DYANStringValue(user, @[@"nickname", @"nickName"]));
        if (![n isEqualToString:target]) continue;
        // 同昵称可能有多个模型（信息流的半成品模型只有纯数字内部号，
        // 主页/完整模型才有带字母的抖音号），扫完再挑，不能第一个就返回
        best = DYANPickBetterID(best, DYANBestIDFromObject(user));
        if (best && !DYANIsPureNumericID(best)) break;
    }
    return best;
}

static NSString *DYANIDFromPageCandidates(NSString *nickname) {
    if (![NSThread isMainThread]) return nil;
    NSMutableArray *candidates = [NSMutableArray array];
    NSInteger budget = 6000;
    NSInteger order = 0;
    for (UIWindow *window in [UIApplication sharedApplication].windows) {
        if (window.hidden) continue;
        DYANCollectCandidatesFromView(window, candidates, &budget, &order);
        NSMutableArray *vcs = [NSMutableArray array];
        DYANCollectViewControllers(window.rootViewController, vcs, 0);
        for (UIViewController *vc in vcs) {
            for (NSString *key in @[@"currentVisibleAwemeModel", @"currentAwemeModel",
                                    @"currentAweme", @"awemeModel"]) {
                if (![vc respondsToSelector:NSSelectorFromString(key)]) continue;
                NSDictionary *ci = DYANInfoFromAwemeObject(DYANSafeValue(vc, key));
                if (ci) [candidates addObject:@{@"info": ci}];
                break;
            }
        }
    }
    NSString *best = nil;
    for (NSDictionary *c in candidates) {
        NSDictionary *ci = c[@"info"];
        if ([DYANNormalizedNickname(ci[@"nickname"])
             isEqualToString:DYANNormalizedNickname(nickname)]) {
            best = DYANPickBetterID(best, ci[@"douyinID"]);
            if (best && !DYANIsPureNumericID(best)) break;
        }
    }
    return best;
}

static void DYANPollPanel(void) {
    NSDictionary *info = DYANInfoFromPanel();
    if (info) {
        // 登记表和页面候选都查，带字母的主页抖音号优先于纯数字内部号
        NSString *foundID = DYANPickBetterID(
            DYANIDFromRegistry(info[@"nickname"]),
            DYANIDFromPageCandidates(info[@"nickname"]));
        // 上一轮已找到带字母的抖音号时，这一轮没找到/只找到纯数字也不能把它冲掉
        __block NSString *previousID = nil;
        dispatch_sync(gInfoQueue, ^{
            if ([gPanelInfo[@"nickname"] isEqualToString:info[@"nickname"]] &&
                [gPanelInfo[@"publishDate"] isEqualToDate:info[@"publishDate"]]) {
                previousID = gPanelInfo[@"douyinID"];
            }
        });
        foundID = DYANPickBetterID(previousID, foundID);
        if (foundID) {
            NSMutableDictionary *m = [info mutableCopy];
            m[@"douyinID"] = foundID;
            info = m;
            NSLog(@"%@ 面板阶段已补抖音号: %@ -> %@", kLogPrefix, info[@"nickname"], foundID);
        }
    }
    if (info) {
        dispatch_async(gInfoQueue, ^{
            if (![gPanelInfo[@"nickname"] isEqualToString:info[@"nickname"]] ||
                ![gPanelInfo[@"publishDate"] isEqualToDate:info[@"publishDate"]]) {
                NSLog(@"%@ 面板作者: %@ %@", kLogPrefix, info[@"nickname"], info[@"publishDate"]);
            }
            gPanelInfo = info;
            gPanelInfoAt = [NSDate date];
        });
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ DYANPollPanel(); });
}

static NSDictionary *DYANCurrentInfo(void) {
    __block NSDictionary *info = DYANInfoFromPanel();
    __block NSDictionary *storedPanel = nil;
    dispatch_sync(gInfoQueue, ^{
        if (gPanelInfo && [[NSDate date] timeIntervalSinceDate:gPanelInfoAt] < 900) {
            storedPanel = gPanelInfo;
        }
    });
    if (!info) info = storedPanel;
    if (info) {
        // 面板只有昵称和发布时间，抖音号按昵称从各来源补。
        // 所有来源都收集候选再挑：带字母的主页抖音号优先于纯数字内部号，
        // 不能让缓存/登记表里先到的纯数字挡住后面的英文+数字抖音号。
        NSString *nickname = info[@"nickname"];
        __block NSString *foundID = info[@"douyinID"];
        if ([storedPanel[@"nickname"] isEqualToString:nickname] &&
            [storedPanel[@"publishDate"] isEqualToDate:info[@"publishDate"]]) {
            // 面板阶段提前找好的抖音号，保存时实时读面板不能把它丢掉
            foundID = DYANPickBetterID(foundID, storedPanel[@"douyinID"]);
        }
        dispatch_sync(gInfoQueue, ^{
            foundID = DYANPickBetterID(foundID, gInfoByNickname[nickname][@"douyinID"]);
            if ([gBoundInfo[@"nickname"] isEqualToString:nickname]) {
                foundID = DYANPickBetterID(foundID, gBoundInfo[@"douyinID"]);
            }
            if ([gPendingInfo[@"nickname"] isEqualToString:nickname]) {
                foundID = DYANPickBetterID(foundID, gPendingInfo[@"douyinID"]);
            }
            if ([gLatestInfo[@"nickname"] isEqualToString:nickname]) {
                foundID = DYANPickBetterID(foundID, gLatestInfo[@"douyinID"]);
            }
        });
        foundID = DYANPickBetterID(foundID, DYANIDFromRegistry(nickname));
        if ([NSThread isMainThread]) {
            foundID = DYANPickBetterID(foundID, DYANIDFromPageCandidates(nickname));
        }
        NSLog(@"%@ 按昵称找抖音号: %@", kLogPrefix, foundID ?: @"没找到");
        if (foundID) {
            NSMutableDictionary *m = [info mutableCopy];
            m[@"douyinID"] = foundID;
            info = m;
        }
        dispatch_async(gInfoQueue, ^{ gPanelInfo = nil; gPanelInfoAt = nil; });
        NSLog(@"%@ 使用面板作者: %@ 抖音号=%@", kLogPrefix, info[@"nickname"], info[@"douyinID"]);
        return info;
    }
    dispatch_sync(gInfoQueue, ^{
        NSDate *now = [NSDate date];
        if (gPendingInfo && [now timeIntervalSinceDate:gPendingInfoAt] < 600) {
            info = gPendingInfo;
        } else if (gBoundInfo && [now timeIntervalSinceDate:gBoundInfoAt] < 240) {
            info = gBoundInfo;
        } else if (gBoundAwemeID && [now timeIntervalSinceDate:gBoundAwemeIDAt] < 180) {
            info = gInfoByAwemeID[gBoundAwemeID];
        }
    });
    if (info) {
        // 解析面板不显示抖音号、接口数据里也可能没有：用抖音信息流数据里
        // 同昵称作者的抖音号补上（昵称+发布时间都对上才补，避免同名误补）
        if (info[@"nickname"]) {
            __block NSDictionary *known = nil;
            dispatch_sync(gInfoQueue, ^{ known = gInfoByNickname[info[@"nickname"]]; });
            NSDate *d1 = info[@"publishDate"], *d2 = known[@"publishDate"];
            if (known && (!d1 || !d2 || fabs([d1 timeIntervalSinceDate:d2]) < 120)) {
                NSString *better = DYANPickBetterID(info[@"douyinID"], known[@"douyinID"]);
                better = DYANPickBetterID(better, DYANIDFromRegistry(info[@"nickname"]));
                if (better && ![better isEqualToString:info[@"douyinID"]]) {
                    NSMutableDictionary *m = [info mutableCopy];
                    m[@"douyinID"] = better;
                    info = m;
                    NSLog(@"%@ 已补抖音号: %@", kLogPrefix, better);
                }
            }
        }
        NSLog(@"%@ 使用绑定作者(%@): %@", kLogPrefix, info[@"source"], info[@"nickname"]);
        // 用一次就清掉，避免下一个作品还套用这个作者
        dispatch_async(gInfoQueue, ^{
            gBoundInfo = nil; gBoundInfoAt = nil;
            gPendingInfo = nil; gPendingInfoAt = nil;
            gBoundAwemeID = nil; gBoundAwemeIDAt = nil;
        });
        return info;
    }
    info = DYANInfoFromCurrentPage();
    if (info) return info;
    return DYANLatestInfoIfFresh();
}

// 测试版提示：保存时在屏幕上短暂显示抓到的作者，方便立刻核对对不对
static void DYANShowToast(NSDictionary *info) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            UIWindow *window = nil;
            for (UIWindow *w in [UIApplication sharedApplication].windows) {
                if (!w.hidden && w.alpha > 0.05) window = w;
            }
            if (!window) return;
            UILabel *label = [[UILabel alloc] init];
            label.text = [NSString stringWithFormat:@"作者信息: %@ (%@)",
                          info[@"nickname"] ?: @"?", info[@"douyinID"] ?: @"?"];
            label.font = [UIFont systemFontOfSize:14];
            label.textColor = [UIColor whiteColor];
            label.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.75];
            label.textAlignment = NSTextAlignmentCenter;
            label.layer.cornerRadius = 8;
            label.clipsToBounds = YES;
            CGFloat width = MIN(window.bounds.size.width - 40, 340);
            label.frame = CGRectMake((window.bounds.size.width - width) / 2,
                                     window.bounds.size.height * 0.18, width, 36);
            [window addSubview:label];
            [UIView animateWithDuration:0.4 delay:1.6 options:0 animations:^{
                label.alpha = 0;
            } completion:^(__unused BOOL finished) {
                [label removeFromSuperview];
            }];
        } @catch (__unused NSException *e) {
        }
    });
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

        DYANSwizzle([NSURLSession class],
                    @selector(downloadTaskWithURL:completionHandler:),
                    (IMP)hooked_downloadTaskWithURL,
                    (IMP *)&orig_downloadTaskWithURL);
        DYANSwizzle([NSURLSession class],
                    @selector(downloadTaskWithRequest:completionHandler:),
                    (IMP)hooked_downloadTaskWithRequest,
                    (IMP *)&orig_downloadTaskWithRequest);
        DYANSwizzle([NSURLSession class],
                    @selector(dataTaskWithURL:completionHandler:),
                    (IMP)hooked_dataTaskWithURL,
                    (IMP *)&orig_dataTaskWithURL);
        DYANSwizzle([NSURLSession class],
                    @selector(dataTaskWithRequest:completionHandler:),
                    (IMP)hooked_dataTaskWithRequest,
                    (IMP *)&orig_dataTaskWithRequest);

        DYANPollForDYinsClasses(300);
        DYANPollPanel();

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
    gInfoByAwemeID = [NSMutableDictionary dictionary];
    gInfoByURLPath = [NSMutableDictionary dictionary];
    gHookedDYinsClasses = [NSMutableSet set];
    gInfoByNickname = [NSMutableDictionary dictionary];
    gUserModels = [NSHashTable weakObjectsHashTable];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        DYANInstallHooks();
    });
}
