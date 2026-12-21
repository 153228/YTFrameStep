#import <ImageIO/ImageIO.h>

static NSURL *ComparisonThumbnailURL(id value) {
    NSURL *url = [value isKindOfClass:NSString.class] ? [NSURL URLWithString:value] : value;
    if (![url isKindOfClass:NSURL.class] || ![url.scheme isEqualToString:@"https"]) return nil;
    NSString *host = url.host.lowercaseString;
    return [host isEqualToString:@"ytimg.com"] || [host hasSuffix:@".ytimg.com"] ? url : nil;
}

static NSString *ThumbnailVariant(NSURL *url) {
    NSString *name = url.lastPathComponent.stringByDeletingPathExtension;
    NSSet *variants = [NSSet setWithArray:@[@"default",@"mqdefault",@"hqdefault",@"sddefault",@"maxresdefault",
        @"hq720",@"hq720_custom_1",@"hq720_custom_2",@"hq720_custom_3",@"0",@"1",@"2",@"3"]];
    return [variants containsObject:name] ? name : @"vector-or-unclassified";
}

static void HistoryThumbnailCandidates(UIView *view, NSMutableArray *samples, NSUInteger *budget) {
    if (!view || !*budget || view.hidden || view.alpha < 0.01) return;
    --*budget;
    if ([view isKindOfClass:UIImageView.class]) {
        UIImageView *imageView = (id)view;
        UIImage *image = imageView.image ?: imageView.highlightedImage;
        CGSize size = view.bounds.size;
        if (image && size.width >= 36 && size.height >= 24) {
            CGImageRef bitmap = image.CGImage;
            CGFloat width = bitmap ? CGImageGetWidth(bitmap) : image.size.width * image.scale;
            CGFloat height = bitmap ? CGImageGetHeight(bitmap) : image.size.height * image.scale;
            NSMutableDictionary *row = [@{@"viewClass":DetailType(view), @"imagePixels":@[@(width),@(height)],
                                          @"displayPoints":@[@(size.width),@(size.height)], @"contentMode":@(view.contentMode)} mutableCopy];
            for (NSString *key in @[@"imageURL",@"thumbnailURL",@"currentURL",@"URL"]) {
                NSURL *url = ComparisonThumbnailURL(ObjectValue(view,key));
                if (url) { row[@"sourceProperty"] = key; row[@"sourceVariant"] = ThumbnailVariant(url); break; }
                if ([view respondsToSelector:NSSelectorFromString(key)]) {
                    NSMutableArray *available = row[@"urlGetters"] ?: [NSMutableArray array];
                    [available addObject:key];
                    row[@"urlGetters"] = available;
                }
            }
            [samples addObject:row];
        }
    }
    for (UIView *child in view.subviews) HistoryThumbnailCandidates(child,samples,budget);
}

static void ShareCoverComparison(UIViewController *host, UICollectionViewCell *cell, NSDictionary *history,
                                 NSURL *libraryURL) {
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithURL:libraryURL
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        NSMutableDictionary *report = [history mutableCopy];
        NSMutableDictionary *library = [@{@"sourceVariant":ThumbnailVariant(libraryURL),
                                           @"origin":@"same URL used by the library card", @"displayPoints":@[@144,@81], @"contentMode":@"aspectFill"} mutableCopy];
        if (data.length && data.length <= 20971520) {
            CGImageSourceRef source = CGImageSourceCreateWithData((__bridge CFDataRef)data,NULL);
            if (source) {
                NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source,0,NULL));
                NSNumber *width = properties[(__bridge NSString *)kCGImagePropertyPixelWidth];
                NSNumber *height = properties[(__bridge NSString *)kCGImagePropertyPixelHeight];
                if (width && height) library[@"imagePixels"] = @[width,height];
                CFRelease(source);
            }
        }
        if ([response isKindOfClass:NSHTTPURLResponse.class]) library[@"httpStatus"] = @(((NSHTTPURLResponse *)response).statusCode);
        if (error) library[@"networkErrorCode"] = @(error.code);
        report[@"libraryImage"] = library;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!host.viewIfLoaded.window || host.presentedViewController) return;
            NSData *json = [NSJSONSerialization dataWithJSONObject:report options:NSJSONWritingPrettyPrinted error:NULL];
            NSURL *file = [[NSURL fileURLWithPath:NSTemporaryDirectory()] URLByAppendingPathComponent:@"YTClipCoverComparison-0.2.84.json"];
            if (![json writeToURL:file atomically:YES]) return;
            UIActivityViewController *share = [[UIActivityViewController alloc] initWithActivityItems:@[file] applicationActivities:nil];
            share.popoverPresentationController.sourceView = cell.window ? cell : host.view;
            [host presentViewController:share animated:YES completion:nil];
        });
    }];
    [task resume];
}

static void ChooseCoverComparison(UIViewController *host, UICollectionView *list, CGPoint point) {
    NSIndexPath *index = [list indexPathForItemAtPoint:[list.window convertPoint:point toView:list]];
    UICollectionViewCell *cell = index ? [list cellForItemAtIndexPath:index] : nil;
    if (!cell) return;
    NSMutableArray *samples = [NSMutableArray array];
    NSUInteger budget = 160;
    HistoryThumbnailCandidates(cell,samples,&budget);
    NSDictionary *history = @{@"probeVersion":@"0.2.84",@"historyCellClass":DetailType(cell),
                              @"historyImages":samples,@"pairing":@"video confirmed manually"};
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSDictionary *saved = [prefs dictionaryForKey:ClipStore] ?: @{};
    NSDictionary *metadata = [prefs dictionaryForKey:@"YTTimeProbe.VideoInfo.v1"] ?: @{};
    UIAlertController *chooser = [UIAlertController alertControllerWithTitle:@"选择同一个视频"
        message:@"选择刚才双指长按的历史记录条目对应的视频。" preferredStyle:UIAlertControllerStyleAlert];
    [chooser addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    NSUInteger added = 0;
    for (NSString *key in [saved.allKeys sortedArrayUsingSelector:@selector(compare:)]) {
        if (added >= 12) break;
        if (![saved[key] isKindOfClass:NSArray.class] || ![saved[key] count] || ![metadata[key] isKindOfClass:NSDictionary.class]) continue;
        NSString *title = metadata[key][@"title"];
        NSURL *url = ComparisonThumbnailURL(metadata[key][@"poster"]);
        NSString *variant = ThumbnailVariant(url);
        BOOL standard = !url || [variant isEqualToString:@"default"] || [variant isEqualToString:@"mqdefault"];
        if (standard && key.length == 11 && ![key stringByTrimmingCharactersInSet:
            [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"]].length) {
            url = [NSURL URLWithString:[NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/hqdefault.jpg",key]];
        }
        if (!url || ![title isKindOfClass:NSString.class] || !title.length) continue;
        added++;
        [chooser addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 350*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
                ShareCoverComparison(host,cell,history,url);
            });
        }]];
    }
    if (!added) chooser.message = @"片段库中还没有带视频标题的条目。";
    [host presentViewController:chooser animated:YES completion:nil];
}

