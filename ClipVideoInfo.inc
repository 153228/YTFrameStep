static id ClipInfoValue(id object, NSString *key) {
    return [object isKindOfClass:NSDictionary.class] ? object[key] : ReadObject(object,key);
}

static NSString *ClipInfoText(id value) {
    if ([value isKindOfClass:NSString.class] && [value length] && [value length] <= 2048) return value;
    for (NSString *key in @[@"simpleText",@"text",@"string"]) {
        id text = ClipInfoValue(value,key);
        if ([text isKindOfClass:NSString.class] && [text length] && [text length] <= 2048) return text;
    }
    return nil;
}

static NSString *ClipInfoID(id value) {
    for (NSString *key in @[@"videoId",@"videoID",@"contentVideoID"]) {
        NSString *candidate = ClipInfoText(ClipInfoValue(value,key));
        if (candidate.length == 11) return candidate;
    }
    return nil;
}

static double ClipInfoNumber(id object, NSString *key) {
    id value = ClipInfoValue(object,key);
    if ([value isKindOfClass:NSNumber.class]) return [value doubleValue];
    if ([value isKindOfClass:NSString.class]) {
        NSScanner *scanner = [NSScanner scannerWithString:value];
        double number = NAN;
        if ([scanner scanDouble:&number] && scanner.isAtEnd) return number;
    }
    SEL selector = NSSelectorFromString(key);
    NSMethodSignature *signature = [object methodSignatureForSelector:selector];
    if (!signature || signature.numberOfArguments != 2) return NAN;
    switch (signature.methodReturnType[0]) {
        case 'i': return ((int (*)(id,SEL))objc_msgSend)(object,selector);
        case 'I': return ((unsigned int (*)(id,SEL))objc_msgSend)(object,selector);
        case 'q': return ((long long (*)(id,SEL))objc_msgSend)(object,selector);
        case 'Q': return ((unsigned long long (*)(id,SEL))objc_msgSend)(object,selector);
        case 'f': return ((float (*)(id,SEL))objc_msgSend)(object,selector);
        case 'd': return ((double (*)(id,SEL))objc_msgSend)(object,selector);
        default: return NAN;
    }
}

static BOOL ClipInfoValidDuration(double value) {
    return isfinite(value) && value >= 1 && value <= 864000;
}


static NSDictionary *ClipFieldsFromMatchedResponse(id response, NSString *expectedID) {
    if (!response || expectedID.length != 11) return nil;
    id data = ClipInfoValue(response,@"playerData");
    id details = ClipInfoValue(response,@"videoDetails") ?: ClipInfoValue(data,@"videoDetails");
    NSArray *layers = @[details ?: NSNull.null, data ?: NSNull.null, response];
    BOOL verified = NO;
    for (id layer in layers) {
        NSString *identifier = ClipInfoID(layer);
        if (identifier && ![identifier isEqualToString:expectedID]) return nil;
        if (identifier) verified = YES;
    }
    if (!verified) return nil;
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (id layer in layers) {
        for (NSString *key in @[@"title",@"videoTitle",@"headline",@"author",@"channelTitle",@"ownerChannelName",@"authorName",@"channelName"]) {
            NSString *field = [@[@"title",@"videoTitle",@"headline"] containsObject:key] ? @"title" : @"author";
            if (!fields[field]) fields[field] = ClipInfoText(ClipInfoValue(layer,key));
        }
        if (!fields[@"duration"]) {
            for (NSString *key in @[@"lengthSeconds",@"durationSeconds",@"approxDurationMs"]) {
                double duration = ClipInfoNumber(layer,key);
                if ([key isEqualToString:@"approxDurationMs"]) duration /= 1000;
                if (ClipInfoValidDuration(duration)) {
                    fields[@"duration"] = @((NSInteger)llround(duration));
                    break;
                }
            }
        }
        id thumbs = ClipInfoValue(ClipInfoValue(layer,@"thumbnail"),@"thumbnails");
        if (![thumbs isKindOfClass:NSArray.class] || [thumbs count] > 24) continue;
        for (id thumbnail in [thumbs reverseObjectEnumerator]) {
            id raw = ClipInfoValue(thumbnail,@"url");
            NSURL *url = [raw isKindOfClass:NSString.class] ? [NSURL URLWithString:raw] : raw;
            if (![url isKindOfClass:NSURL.class] || ![url.scheme isEqualToString:@"https"]) continue;
            NSString *host = url.host.lowercaseString;
            if (![host isEqualToString:@"ytimg.com"] && ![host hasSuffix:@".ytimg.com"]) continue;
            double width = ClipInfoNumber(thumbnail,@"width");
            double height = ClipInfoNumber(thumbnail,@"height");
            double pixels = isfinite(width) && width > 0 && isfinite(height) && height > 0 ? width * height : 0;
            if (!fields[@"poster"] || pixels > [fields[@"posterPixels"] doubleValue]) {
                fields[@"poster"] = url.absoluteString;
                fields[@"posterPixels"] = @(pixels);
            }
        }
    }
    return fields.count ? fields : nil;
}

static NSDictionary *ClipInfoAtSave(UIViewController *controller, UIView *player, NSString *expectedID) {
    NSMutableArray *queue = [NSMutableArray array];
    if (controller) [queue addObject:controller];
    if (player) [queue addObject:player];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < queue.count && i < 40; i++) {
        id owner = queue[i];
        if ([seen containsObject:owner]) continue;
        [seen addObject:owner];
        NSDictionary *values = ClipFieldsFromMatchedResponse(owner,expectedID);
        for (NSString *key in @[@"title",@"author",@"duration"]) if (!fields[key]) fields[key] = values[key];
        if (values[@"poster"] && (!fields[@"poster"] || [values[@"posterPixels"] doubleValue] > [fields[@"posterPixels"] doubleValue])) {
            fields[@"poster"] = values[@"poster"];
            fields[@"posterPixels"] = values[@"posterPixels"];
        }
        for (NSString *key in @[@"contentPlayerResponse",@"playerResponse",@"activeVideo",@"videoData",@"playerData",
                                @"parentViewController",@"_youtubeiOSPlayerViewController",@"playbackController",
                                @"overlayViewController",@"eventsDelegate",@"parentResponder",@"nextResponder"]) {
            if (queue.count >= 40) break;
            id related = ReadObject(owner,key);
            if (related && ![seen containsObject:related] && ![queue containsObject:related]) [queue addObject:related];
        }
    }
    return fields.copy;
}

static void SaveMatchedClipInfo(NSString *videoID, NSDictionary *fields) {
    if (videoID.length != 11 || !fields.count) return;
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *cache = [[prefs dictionaryForKey:@"YTTimeProbe.VideoInfo.v1"] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *item = [cache[videoID] mutableCopy] ?: [NSMutableDictionary dictionary];
    NSMutableDictionary *updates = [fields mutableCopy];
    if (item[@"poster"] && [item[@"posterPixels"] doubleValue] > [updates[@"posterPixels"] doubleValue]) {
        [updates removeObjectForKey:@"poster"];
        [updates removeObjectForKey:@"posterPixels"];
    }
    [item addEntriesFromDictionary:updates];
    if (![item isEqual:cache[videoID]]) {
        cache[videoID] = item;
        [prefs setObject:cache forKey:@"YTTimeProbe.VideoInfo.v1"];
    }
}
