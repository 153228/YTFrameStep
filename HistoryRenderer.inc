static NSString *DetailString(id value, NSMutableDictionary *methods) {
    if ([value isKindOfClass:NSString.class]) return value;
    for (NSString *key in @[@"simpleText",@"text",@"string"]) {
        id nested = DetailRead(value,key,@[],methods);
        if ([nested isKindOfClass:NSString.class] && [nested length]) return nested;
    }
    id runs = DetailRead(value,@"runs",@[],methods);
    if (![runs isKindOfClass:NSArray.class] || [runs count] > 32) return nil;
    NSMutableString *text = [NSMutableString string];
    for (id run in runs) {
        id part = DetailRead(run,@"text",@[],methods);
        if ([part isKindOfClass:NSString.class]) [text appendString:part];
    }
    return text.length ? text : nil;
}

static NSDictionary *DetailMetadata(id model, NSMutableDictionary *methods) {
    NSMutableDictionary *fields = [NSMutableDictionary dictionary];
    for (NSString *key in @[@"title",@"headline",@"author",@"shortBylineText",@"longBylineText",@"ownerText"]) {
        NSString *field = [@[@"title",@"headline"] containsObject:key] ? @"title" : @"author";
        if (fields[field]) continue;
        NSString *value = DetailString(DetailRead(model,key,@[],methods),methods);
        if (value.length && value.length <= 2048) fields[field] = value;
    }
    id thumbnails = DetailRead(DetailRead(model,@"thumbnail",@[],methods),@"thumbnails",@[],methods);
    if ([thumbnails isKindOfClass:NSArray.class] && [thumbnails count] <= 24) {
        for (id thumbnail in [thumbnails reverseObjectEnumerator]) {
            id value = DetailRead(thumbnail,@"url",@[],methods);
            NSURL *url = [value isKindOfClass:NSString.class] ? [NSURL URLWithString:value] : nil;
            NSString *host = url.host.lowercaseString;
            if ([url.scheme isEqualToString:@"https"] &&
                ([host isEqualToString:@"ytimg.com"] || [host hasSuffix:@".ytimg.com"])) {
                fields[@"poster"] = url.absoluteString;
                break;
            }
        }
    }
    return fields;
}

static void InspectHistoryRenderer(id object, NSString *path, NSSet *savedIDs, NSMutableArray *findings,
                                   NSMutableDictionary *methods, NSHashTable *seen, NSMutableDictionary *matches,
                                   NSUInteger depth, NSUInteger *budget) {
    if (!object || !*budget || depth > 9 || [seen containsObject:object]) return;
    --*budget;
    [seen addObject:object];
    if ([object isKindOfClass:NSArray.class]) {
        NSUInteger i = 0;
        for (id child in object) {
            if (i++ >= 80 || !*budget) break;
            InspectHistoryRenderer(child,[path stringByAppendingString:@"[]"],savedIDs,findings,methods,seen,matches,depth+1,budget);
        }
        return;
    }
    NSString *type = DetailType(object);
    if (![type hasPrefix:@"YT"]) return;
    NSString *videoID = DetailString(DetailRead(object,@"videoId",@[],methods),methods);
    if (!videoID.length) videoID = DetailString(DetailRead(object,@"videoID",@[],methods),methods);
    if (videoID.length == 11) {
        BOOL matched = [savedIDs containsObject:videoID];
        if (matched || findings.count < 20) {
            NSDictionary *fields = DetailMetadata(object,methods);
            [findings addObject:@{@"path":path,@"class":type,@"matchesSavedVideo":@(matched),
                                  @"availableFields":[fields.allKeys sortedArrayUsingSelector:@selector(compare:)]}];
            if (matched && fields.count) {
                NSMutableDictionary *combined = [matches[videoID] mutableCopy] ?: [NSMutableDictionary dictionary];
                [combined addEntriesFromDictionary:fields];
                matches[videoID] = combined;
            }
        }
    }
    for (NSString *key in @[@"sectionRenderers",@"contents",@"content",@"items",@"videoRenderer",@"videoWithContextRenderer",
                            @"gridVideoRenderer",@"compactVideoRenderer",@"richItemRenderer",@"richGridRenderer",
                            @"itemSectionRenderer",@"shelfRenderer",@"verticalListRenderer",@"sectionListRenderer",
                            @"renderer",@"viewModel",@"model",@"navigationEndpoint",@"watchEndpoint"]) {
        id value = DetailRead(object,key,@[],methods);
        if (value) InspectHistoryRenderer(value,[path stringByAppendingFormat:@".%@",key],savedIDs,findings,methods,seen,matches,depth+1,budget);
    }
}

