#import "../Sources/AirlineLogoStore.h"
#import "../Sources/DepartureBoardView.h"
#import "../Sources/LiveFlightStore.h"
#import <Cocoa/Cocoa.h>
#import <ScreenSaver/ScreenSaver.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <objc/runtime.h>
#import <sys/file.h>
#import <unistd.h>

@interface DBBoardView (RenderingTests)
@property(nonatomic) NSTimeInterval startTime;
- (BOOL)updateAtDate:(NSDate *)date uptime:(NSTimeInterval)uptime;
- (NSInteger)airportRowCountForArea:(NSRect)area;
- (CGFloat)airportHeaderHeight:(NSRect)area;
@end

// An in-process HTTP fixture guarantees these checks never use a real API key or network.
@interface DBFixtureTask : NSObject
@property(nonatomic, copy) void (^complete)(void);
- (void)resume;
@end
@implementation DBFixtureTask

- (void)resume {

    self.complete();
}

@end

@interface DBFixtureSession : NSObject
@property(nonatomic) NSInteger calls;
@property(nonatomic) NSInteger status;
@property(nonatomic, copy) NSString *retryAfter;
@property(nonatomic, copy) NSDictionary *quotaHeaders;
- (id)dataTaskWithRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completion;
@end
@implementation DBFixtureSession

- (id)dataTaskWithRequest:(NSURLRequest *)request
        completionHandler:(void (^)(NSData *, NSURLResponse *, NSError *))completion {

    self.calls++;
    DBFixtureTask *task = DBFixtureTask.new;
    NSMutableDictionary *headers = [@{@"Retry-After" : self.retryAfter ?: @"7200"} mutableCopy];
    [headers addEntriesFromDictionary:self.quotaHeaders ?: @{}];
    NSHTTPURLResponse *response = [[NSHTTPURLResponse alloc] initWithURL:request.URL
                                                              statusCode:self.status
                                                             HTTPVersion:@"HTTP/1.1"
                                                            headerFields:headers];
    task.complete = ^{
        completion([@"{\"departures\":[]}" dataUsingEncoding:NSUTF8StringEncoding], response, nil);
    };
    return task;
}

@end

static BOOL VerifyProviderRequestCoalescing(Class store) {

    NSString *directory =
        [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:directory
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    Method pathMethod = class_getClassMethod(store, NSSelectorFromString(@"cacheURLForAirport:"));
    Method keyMethod = class_getClassMethod(store, @selector(APIKey));
    Method sessionMethod = class_getClassMethod(NSURLSession.class, @selector(sharedSession));
    IMP oldPath = method_getImplementation(pathMethod),
        oldKey = method_getImplementation(keyMethod),
        oldSession = method_getImplementation(sessionMethod);
    __block NSString *key = @"fixture-key";
    DBFixtureSession *session = DBFixtureSession.new;
    IMP pathMock = imp_implementationWithBlock(^NSURL *(id receiver, NSString *airport) {
        return [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:
                                                     [airport stringByAppendingString:@".json"]]];
    });
    IMP keyMock = imp_implementationWithBlock(^NSString *(id receiver) {
        return key;
    });
    IMP sessionMock = imp_implementationWithBlock(^id(id receiver) {
        return session;
    });
    method_setImplementation(pathMethod, pathMock);
    method_setImplementation(keyMethod, keyMock);
    method_setImplementation(sessionMethod, sessionMock);
    BOOL passed = YES;
    @try {
        NSArray *(*locations)(void) = dlsym(RTLD_DEFAULT, "DBLocations");
        NSInteger scenario = 0;

        for (NSNumber *status in @[ @429, @403, @503 ]) {
            scenario++;
            key = [NSString stringWithFormat:@"fixture-key-%ld", (long)scenario];
            session.status = status.integerValue;
            NSInteger before = session.calls;

            for (NSDictionary *location in locations()) {
                [store refreshAirport:location[@"code"] error:NULL];
            }
            passed &= session.calls == before + 1;
            NSDictionary *retry = [NSDictionary
                dictionaryWithContentsOfFile:
                    [directory stringByAppendingPathComponent:@"provider.retry.plist"]];
            passed &= [retry[@"retryAt"] timeIntervalSinceNow] > 7190;
            passed &= ![retry[@"credential"] isEqual:key];
            session.status = 200;
            key = [key stringByAppendingString:@"-replacement"];
            // A fresh key can retry immediately; the second attempt reuses the successful cache.
            NSString *airport = locations()[scenario - 1][@"code"];
            [store refreshAirport:airport error:NULL];
            [store refreshAirport:airport error:NULL];
            passed &= session.calls == before + 2;
            fprintf(stdout,
                    "macOS HTTP %ld fixture: 40 airport refreshes -> 1 request; key replacement -> "
                    "1 request\n",
                    (long)status.integerValue);
        }
        key = @"quota-fixture-key";
        session.status = 429;
        session.quotaHeaders = @{
            @"x-ratelimit-api-units-limit" : @"400",
            @"x-ratelimit-api-units-remaining" : @"0",
            @"x-ratelimit-api-units-reset" : @"96696",
            @"x-ratelimit-requests-remaining" : @"1400"
        };
        [store validateAPIKeyForAirport:@"HND" error:NULL];
        NSString *statePath = [directory stringByAppendingPathComponent:@"provider.retry.plist"];
        NSMutableDictionary *state =
            [[NSDictionary dictionaryWithContentsOfFile:statePath] mutableCopy];
        passed &= [state[@"quotaLimit"] integerValue] == 400;
        passed &= [state[@"quotaRemaining"] integerValue] == 0;
        passed &= [state[@"retryAt"] timeIntervalSinceNow] > 96000;
        passed &= [[store failureDescriptionForAirport:@"HND"] containsString:@"400"];
        NSInteger before = session.calls;
        [store validateAPIKeyForAirport:@"HND" error:NULL];
        passed &= session.calls == before;
        [state removeObjectForKey:@"checkedAt"];
        [state writeToFile:statePath atomically:YES];
        NSString *validationPath =
            [directory stringByAppendingPathComponent:@"provider.validation.plist"];
        NSMutableDictionary *validation =
            [[NSDictionary dictionaryWithContentsOfFile:validationPath] mutableCopy];
        validation[@"checkedAt"] = [NSDate dateWithTimeIntervalSinceNow:-61];
        [validation writeToFile:validationPath atomically:YES];
        session.status = 200;
        session.quotaHeaders = nil;
        passed &= [store validateAPIKeyForAirport:@"HND" error:NULL];
        passed &= session.calls == before + 1;
        passed &= [store failureDescriptionForAirport:@"HND"].length == 0;
        NSError *cooldownError = nil;
        passed &= ![store validateAPIKeyForAirport:@"HND" error:&cooldownError];
        passed &= cooldownError.code == 3 && session.calls == before + 1;
        puts("macOS quota fixture: unit limit, provider reset, validation cooldown and recovery "
             "passed");
    } @finally {
        method_setImplementation(pathMethod, oldPath);
        method_setImplementation(keyMethod, oldKey);
        method_setImplementation(sessionMethod, oldSession);
        imp_removeBlock(pathMock);
        imp_removeBlock(keyMock);
        imp_removeBlock(sessionMock);
        [NSFileManager.defaultManager removeItemAtPath:directory error:NULL];
    }
    return passed;
}

static BOOL VerifyAPIKeyShortcuts(NSSecureTextField *field) {

    // Redirect only this test's paste operation; never touch the user's clipboard.
    NSPasteboard *clipboard = [NSPasteboard pasteboardWithUniqueName];
    [clipboard setString:@"fixture-pasted-key" forType:NSPasteboardTypeString];
    Method method = class_getClassMethod(NSPasteboard.class, @selector(generalPasteboard));
    IMP original = method_getImplementation(method);
    IMP fixture = imp_implementationWithBlock(^NSPasteboard *(id receiver) {
        return clipboard;
    });
    method_setImplementation(method, fixture);
    BOOL passed = NO;
    @try {
        field.stringValue = @"••••••••••••";
        [field selectText:nil];
        NSText *editor = field.currentEditor;
        editor.selectedRange = NSMakeRange(editor.string.length, 0);
        NSEvent *paste = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                          location:NSZeroPoint
                                     modifierFlags:NSEventModifierFlagCommand
                                         timestamp:0
                                      windowNumber:field.window.windowNumber
                                           context:nil
                                        characters:@"v"
                       charactersIgnoringModifiers:@"v"
                                         isARepeat:NO
                                           keyCode:9];
        BOOL handledPaste = [field.window performKeyEquivalent:paste];
        passed = handledPaste && [editor.string isEqual:@"fixture-pasted-key"];

        if (!passed) {
            fprintf(stderr, "Paste check: class=%s editor=%d handled=%d length=%lu\n",
                    NSStringFromClass(field.class).UTF8String, editor != nil, handledPaste,
                    (unsigned long)editor.string.length);
        }
        NSEvent *select = [NSEvent keyEventWithType:NSEventTypeKeyDown
                                           location:NSZeroPoint
                                      modifierFlags:NSEventModifierFlagCommand
                                          timestamp:0
                                       windowNumber:field.window.windowNumber
                                            context:nil
                                         characters:@"a"
                        charactersIgnoringModifiers:@"a"
                                          isARepeat:NO
                                            keyCode:0];
        passed &= [field.window performKeyEquivalent:select] &&
                  editor.selectedRange.length == editor.string.length;
        [field.window makeFirstResponder:nil];
    } @finally {
        method_setImplementation(method, original);
        imp_removeBlock(fixture);
        [clipboard releaseGlobally];
    }
    return passed;
}

static BOOL VerifyContentDrivenRendering(DBBoardView *board, Class store) {

    board.locationCode = @"HND";
    board.languageMode = @"english";
    board.displayStyle = @"auto";
    board.useSampleData = NO;
    board.startTime = 0;
    board.reducedMotion = YES;
    Method method = class_getClassMethod(store, @selector(rowsForLocation:now:));
    IMP original = method_getImplementation(method);
    IMP mock =
        imp_implementationWithBlock(^NSArray *(id receiver, NSDictionary *location, NSDate *date) {
            return @[ @{@"flight" : @((NSInteger)date.timeIntervalSince1970 / 4)} ];
        });
    method_setImplementation(method, mock);
    [board updateAtDate:[NSDate dateWithTimeIntervalSince1970:1800000005] uptime:40];
    BOOL unchanged = ![board updateAtDate:[NSDate dateWithTimeIntervalSince1970:1800000006]
                                   uptime:41] &&
                     board.preferredAnimationInterval == 1;
    BOOL codeshare = [board updateAtDate:[NSDate dateWithTimeIntervalSince1970:1800000008]
                                  uptime:43];
    BOOL pageChanged = [board updateAtDate:[NSDate dateWithTimeIntervalSince1970:1800000009]
                                    uptime:45];
    method_setImplementation(method, original);
    imp_removeBlock(mock);
    [board reloadSettings];

    if (!unchanged || !codeshare || !pageChanged) {
        fprintf(stderr, "Content redraw check: unchanged=%d codeshare=%d page=%d\n", unchanged,
                codeshare, pageChanged);
    }
    return unchanged && codeshare && pageChanged;
}

static BOOL VerifyAirportAdapters(DBBoardView *board) {

    id (*adapterForLocation)(NSDictionary *) = dlsym(RTLD_DEFAULT, "DBAirportAdapterForLocation");
    NSArray *(*locations)(void) = dlsym(RTLD_DEFAULT, "DBLocations");

    if (!adapterForLocation || !locations) {
        return NO;
    }

    if (locations().count != 40) {
        return NO;
    }
    board.locationCode = @"REMOVED";

    if ([board valueForKey:@"airportAdapter"] || [board valueForKey:@"location"]) {
        return NO;
    }
    [board updateAtDate:[NSDate date] uptime:NSProcessInfo.processInfo.systemUptime];
    NSDictionary *incheon;

    for (NSDictionary *location in locations()) {
        id adapter = adapterForLocation(location);

        if (![location[@"kind"] isEqual:@"airport"] || !adapter) {
            return NO;
        }
        board.locationCode = location[@"code"];

        if (![[[board valueForKey:@"airportAdapter"] valueForKey:@"location"] isEqual:location]) {
            return NO;
        }

        if ([location[@"code"] isEqual:@"ICN"]) {
            incheon = location;
        }
    }
    // Routing follows the profile's adapter identifier, not a hardcoded IATA switch.
    NSMutableDictionary *custom = [incheon mutableCopy];
    custom[@"code"] = @"TEST";

    if ([adapterForLocation(custom) class] != [adapterForLocation(incheon) class]) {
        return NO;
    }
    NSMutableDictionary *display = [custom[@"display"] mutableCopy];
    display[@"adapter"] = @"profile";
    custom[@"display"] = display;
    return [adapterForLocation(custom) class] != [adapterForLocation(incheon) class];
}

static BOOL VerifyFlapTimer(DBBoardView *board) {

    NSDictionary *configuration = board.snapshotConfiguration;
    board.displayStyle = @"flap";
    board.reducedMotion = NO;
    NSMutableDictionary *states = [board valueForKey:@"flapStates"];
    [states removeAllObjects];
    board.needsDisplay = NO;
    BOOL idle = board.preferredAnimationInterval == 1;
    states[@"test"] = @{@"start" : @(NSProcessInfo.processInfo.systemUptime - .1)};
    BOOL moving = fabs(board.preferredAnimationInterval - 1.0 / 30.0) < .001;
    states[@"test"] = @{@"start" : @(NSProcessInfo.processInfo.systemUptime - .8)};
    BOOL settled = board.preferredAnimationInterval == 1;
    board.reducedMotion = YES;
    BOOL reduced = board.preferredAnimationInterval == 1;
    board.reducedMotion = NO;
    board.startTime = 0;
    states[@"test"] = @{@"start" : @100};
    NSDate *frameDate = [NSDate dateWithTimeIntervalSince1970:1800000000];
    [board updateAtDate:frameDate uptime:100.1];
    board.needsDisplay = NO;
    BOOL finalFrame = [board updateAtDate:frameDate uptime:100.8];
    board.needsDisplay = NO;
    BOOL stops = ![board updateAtDate:frameDate uptime:100.9];
    [states removeAllObjects];
    [board applySnapshotConfiguration:configuration];
    BOOL passed = idle && moving && settled && reduced && finalFrame && stops;

    if (!passed) {
        fprintf(stderr, "Flap timer: idle=%d moving=%d settled=%d reduced=%d final=%d stops=%d\n",
                idle, moving, settled, reduced, finalFrame, stops);
    }
    return passed;
}

static BOOL VerifySharedRowsCache(Class store) {

    NSDictionary *flight = @{
        @"number" : @"NH 100",
        @"status" : @"Expected",
        @"scheduledUtc" : @"2026-11-09T06:00:00Z",
        @"destinationCode" : @"HKG",
        @"destinationName" : @"Hong Kong",
        @"gate" : @"101",
        @"variants" : @[
            @{@"number" : @"NH 100", @"airline" : @"ANA"},
            @{@"number" : @"UA 7000", @"airline" : @"United"}
        ]
    };
    __block NSDictionary *snapshot =
        @{@"fetchedAt" : @"2026-11-09T05:00:00Z",
          @"flights" : @[ flight ]};
    Method method = class_getClassMethod(store, @selector(cachedSnapshotForAirport:));
    IMP original = method_getImplementation(method);
    IMP mock = imp_implementationWithBlock(^NSDictionary *(id receiver, NSString *airport) {
        return snapshot;
    });
    method_setImplementation(method, mock);
    NSDictionary *location = @{@"code" : @"HND", @"zone" : @"Asia/Tokyo"};
    NSDate *now = [NSISO8601DateFormatter.new dateFromString:@"2026-11-09T05:00:05Z"];
    NSArray *first = [store rowsForLocation:location now:now];
    NSArray *same = [store rowsForLocation:location now:[now dateByAddingTimeInterval:1.5]];
    NSArray *rotated = [store rowsForLocation:location now:[now dateByAddingTimeInterval:4]];
    BOOL shared = first == same && first.count == 1;
    BOOL cycles = ![first[0][@"flight"] isEqual:rotated[0][@"flight"]];
    NSMutableDictionary *updated = [flight mutableCopy];
    updated[@"gate"] = @"102";
    snapshot = @{@"fetchedAt" : @"2026-11-09T05:00:00Z", @"flights" : @[ updated ]};
    NSArray *fresh = [store rowsForLocation:location now:now];
    BOOL invalidated = [fresh[0][@"gate"] isEqual:@"102"];
    updated[@"scheduledUtc"] = @"2026-11-09T06:00:02Z";
    snapshot = @{@"fetchedAt" : @"2026-11-09T05:00:00Z", @"flights" : @[ [updated copy] ]};
    NSDate *boundary = [NSISO8601DateFormatter.new dateFromString:@"2026-11-09T05:00:01Z"];
    NSArray *beforeMinute = [store rowsForLocation:location now:boundary];
    NSArray *atMinute = [store rowsForLocation:location now:[boundary dateByAddingTimeInterval:1]];
    BOOL minuteChanged = [beforeMinute[0][@"minutes"] integerValue] == 61 &&
                         [atMinute[0][@"minutes"] integerValue] == 60;
    NSDate *expiry = [NSISO8601DateFormatter.new dateFromString:@"2026-11-09T06:30:02Z"];
    NSArray *atExpiry = [store rowsForLocation:location now:expiry];
    NSArray *expired = [store rowsForLocation:location now:[expiry dateByAddingTimeInterval:.5]];
    BOOL expires = atExpiry.count == 1 && expired.count == 0;
    method_setImplementation(method, original);
    imp_removeBlock(mock);
    return shared && cycles && invalidated && minuteChanged && expires;
}

static BOOL VerifySnapshotConfiguration(DBBoardView *board) {

    NSEdgeInsets original = board.contentInsets;
    board.contentInsets = NSEdgeInsetsMake(.04, .01, .08, .01);
    NSDictionary *configuration = board.snapshotConfiguration;
    DBBoardView *copy = [[board.class alloc] initWithFrame:NSMakeRect(0, 0, 640, 360)];
    [copy applySnapshotConfiguration:configuration];
    BOOL matched = [copy.snapshotConfiguration isEqual:configuration];
    board.contentInsets = original;
    return matched;
}

static BOOL VerifyDistinctLocationLabels(Class store) {

    Method method = class_getClassMethod(store, @selector(cachedSnapshotForAirport:));
    IMP original = method_getImplementation(method);
    __block NSDictionary *snapshot;
    IMP mock = imp_implementationWithBlock(^NSDictionary *(id receiver, NSString *airport) {
        return snapshot;
    });
    method_setImplementation(method, mock);
    NSDate *now = [NSISO8601DateFormatter.new dateFromString:@"2026-11-09T05:00:00Z"];
    NSDictionary *location = @{@"code" : @"HND", @"zone" : @"Asia/Tokyo"};
    NSArray *cases = @[
        @[ @"I,I", @"I" ], @[ @" H ,H, H ,h ", @"H" ], @[ @"J, K,J", @"J, K" ],
        @[ @"11-14,11-14,16A", @"11-14, 16A" ], @[ @"", @"" ], @[ @", ,A,,", @"A" ]
    ];
    BOOL passed = YES;

    for (NSArray *test in cases) {
        NSDictionary *flight = @{
            @"number" : @"NH 100",
            @"scheduledUtc" : @"2026-11-09T06:00:00Z",
            @"gate" : test[0],
            @"checkIn" : test[0]
        };
        snapshot = @{@"fetchedAt" : @"2026-11-09T05:00:00Z", @"flights" : @[ flight ]};
        NSArray *rows = [store rowsForLocation:location now:now];
        passed = passed && rows.count == 1 && [rows[0][@"gate"] isEqual:test[1]] &&
                 [rows[0][@"counter"] isEqual:test[1]];
    }
    method_setImplementation(method, original);
    imp_removeBlock(mock);
    return passed;
}

static BOOL VerifyMissingFieldText(void) {

    NSString *(*placeholder)(NSString *, NSString *) = dlsym(RTLD_DEFAULT, "DBValueOrPlaceholder");
    NSString *(*status)(NSString *, NSString *) = dlsym(RTLD_DEFAULT, "DBStatusText");
    NSColor *(*color)(NSString *) = dlsym(RTLD_DEFAULT, "DBColor");

    if (!placeholder || !status || !color) {
        return NO;
    }
    BOOL text = [placeholder(nil, @"en") isEqual:@"—"] &&
                [placeholder(@" \t", @"ja") isEqual:@"—"] &&
                [placeholder(@"A12", @"ko") isEqual:@"A12"] &&
                [status(nil, @"en") isEqual:@"Status unavailable"] &&
                [status(@"scheduled", @"en") isEqual:@"On time"];
    NSColor *first = color(@"123456");
    BOOL reused = first == color(@"123456") && fabs(first.redComponent - 18.0 / 255.0) < .0001 &&
                  fabs(color(nil).redComponent - 1) < .0001;
    return text && reused;
}

static BOOL VerifyCompactScale(DBBoardView *board) {

    NSDictionary *saved = board.snapshotConfiguration;
    board.locationCode = @"ICN";
    board.density = 0;
    board.boardScale = .75;
    NSRect compact = NSMakeRect(0, 0, 1600 / .75, 900 / .75);
    NSInteger compactRows = [board airportRowCountForArea:compact];
    BOOL readable = compactRows >= 24 && compactRows <= 40 &&
                    [board airportHeaderHeight:compact] < compact.size.height * .18;
    board.boardScale = 1;
    NSInteger standardRows = [board airportRowCountForArea:NSMakeRect(0, 0, 1600, 900)];
    board.density = 16;
    BOOL manualRows = [board airportRowCountForArea:compact] == 16;
    [board applySnapshotConfiguration:saved];
    return readable && compactRows > standardRows && manualRows;
}

static BOOL VerifyAirlineLogos(void) {

    Class store = NSClassFromString(@"DBAirlineLogoStore");
    NSImage *tway = [store imageForCarrier:@"TW" icao:nil name:@"T'way Air"];
    NSImage *seoul = [store imageForCarrier:@"RS" icao:@"ASV" name:@"Air Seoul"];
    NSImage *premia = [store imageForCarrier:@"YP" icao:@"APZ" name:@"Air Premia"];
    NSImage *perimeter = [store imageForCarrier:@"YP" icao:@"PAG" name:@"Perimeter Aviation"];
    return tway && seoul && premia && perimeter && premia != perimeter &&
           tway.size.width > tway.size.height && MAX(tway.size.width, tway.size.height) <= 256 &&
           MAX(premia.size.width, premia.size.height) <= 256 &&
           [store imageForCarrier:@"TW" icao:nil name:@"T'way Air"] == tway;
}

static BOOL VerifySystemFontScaling(void) {

    typedef void (*DrawText)(NSString *, NSRect, CGFloat, NSColor *, BOOL, NSTextAlignment, BOOL);
    NSBundle *bundle = [NSBundle bundleForClass:NSClassFromString(@"DBBoardView")];
    void *handle = dlopen(bundle.executablePath.fileSystemRepresentation, RTLD_NOW);
    DrawText draw = (DrawText)dlsym(handle, "DBDrawText");

    if (!draw) {
        return NO;
    }
    typedef NSString *(*StatusText)(NSString *, NSString *);
    StatusText statusText = (StatusText)dlsym(handle, "DBStatusText");

    if (!statusText || ![statusText(@"unknown", @"en") isEqual:@"Status unavailable"] ||
        !statusText(@"unknown", @"fr").length || !statusText(@"boarding", @"en").length) {
        return NO;
    }
    NSBitmapImageRep *bitmap =
        [[NSBitmapImageRep alloc] initWithBitmapDataPlanes:NULL
                                                pixelsWide:120
                                                pixelsHigh:24
                                             bitsPerSample:8
                                           samplesPerPixel:4
                                                  hasAlpha:YES
                                                  isPlanar:NO
                                            colorSpaceName:NSDeviceRGBColorSpace
                                               bytesPerRow:0
                                              bitsPerPixel:0];
    [NSGraphicsContext saveGraphicsState];
    NSGraphicsContext.currentContext = [NSGraphicsContext graphicsContextWithBitmapImageRep:bitmap];
    [NSColor.blackColor setFill];
    NSRectFill(NSMakeRect(0, 0, 120, 24));
    draw(@"12:34", NSMakeRect(0, 0, 120, 12), 40, NSColor.whiteColor, YES, NSTextAlignmentRight,
         YES);
    [NSGraphicsContext restoreGraphicsState];
    NSUInteger visible = 0;

    for (NSUInteger y = 0; y < 24; y++) {
        for (NSUInteger x = 0; x < 120; x++) {
            unsigned char *pixel = bitmap.bitmapData + y * bitmap.bytesPerRow + x * 4;
            visible += pixel[0] > 120 && pixel[1] > 120 && pixel[2] > 120;
        }
    }

    if (handle) {
        dlclose(handle);
    }
    return visible > 30;
}

static BOOL VerifyDiagnosticPrivacy(void) {

    typedef NSDictionary *(*FilterFields)(NSDictionary *);
    typedef void (*LogEvent)(NSString *, NSString *, NSDictionary *);
    FilterFields filter = (FilterFields)dlsym(RTLD_DEFAULT, "DBDiagnosticFields");
    LogEvent log = (LogEvent)dlsym(RTLD_DEFAULT, "DBDiagnosticEvent");

    if (!filter || !log) {
        return NO;
    }
    NSDictionary *input = @{
        @"airport" : @"HND",
        @"status" : @429,
        @"apiKey" : @"diagnostic-secret-sentinel",
        @"url" : @"https://private.example",
        @"responseBody" : @"diagnostic-body-sentinel"
    };
    NSDictionary *safe = filter(input);
    log(@"validation", @"diagnostics.privacy_check", input);
    return safe.count == 2 && [safe[@"airport"] isEqual:@"HND"] && [safe[@"status"] isEqual:@429];
}

static BOOL VerifyAvailabilityStates(Class store) {

    NSString *folder =
        [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:folder
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSURL *url = [NSURL fileURLWithPath:[folder stringByAppendingPathComponent:@"CDG.json"]];
    Method cache = class_getClassMethod(store, @selector(cachedSnapshotForAirport:));
    Method path = class_getClassMethod(store, NSSelectorFromString(@"cacheURLForAirport:"));
    IMP oldCache = method_getImplementation(cache), oldPath = method_getImplementation(path);
    __block NSDictionary *snapshot =
        @{@"fetchedAt" : [NSISO8601DateFormatter.new stringFromDate:NSDate.date],
          @"flights" : @[]};
    IMP mockCache = imp_implementationWithBlock(^id(id receiver, NSString *airport) {
        return snapshot;
    });
    IMP mockPath = imp_implementationWithBlock(^id(id receiver, NSString *airport) {
        return url;
    });
    method_setImplementation(cache, mockCache);
    method_setImplementation(path, mockPath);
    BOOL empty = [store availabilityForAirport:@"CDG"] == DBFlightAvailabilityEmpty;
    snapshot = @{@"fetchedAt" : @"2020-01-01T00:00:00Z", @"flights" : @[]};
    BOOL stale = [store availabilityForAirport:@"CDG"] == DBFlightAvailabilityUnavailable;
    int lock = open([url.path stringByAppendingString:@".lock"].fileSystemRepresentation,
                    O_CREAT | O_RDWR, 0600);
    flock(lock, LOCK_EX);
    BOOL loading = [store availabilityForAirport:@"CDG"] == DBFlightAvailabilityLoading;
    flock(lock, LOCK_UN);
    close(lock);
    [@{@"status" : @429,
       @"retryAt" : [NSDate dateWithTimeIntervalSinceNow:3600],
       @"failures" : @1} writeToFile:[url.path stringByAppendingString:@".retry.plist"]
                          atomically:YES];
    BOOL limited = [store availabilityForAirport:@"CDG"] == DBFlightAvailabilityUnavailable &&
                   [store refreshFailureStatusForAirport:@"CDG"] == 429;
    method_setImplementation(cache, oldCache);
    method_setImplementation(path, oldPath);
    imp_removeBlock(mockCache);
    imp_removeBlock(mockPath);
    [NSFileManager.defaultManager removeItemAtPath:folder error:NULL];
    return empty && stale && loading && limited;
}

static BOOL VerifySharedRefreshLock(Class store) {

    NSString *directory =
        [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    [NSFileManager.defaultManager createDirectoryAtPath:directory
                            withIntermediateDirectories:YES
                                             attributes:nil
                                                  error:NULL];
    NSURL *cacheURL =
        [NSURL fileURLWithPath:[directory stringByAppendingPathComponent:@"flights.json"]];
    Method cacheMethod = class_getClassMethod(store, NSSelectorFromString(@"cacheURLForAirport:"));
    Method refreshMethod =
        class_getClassMethod(store, NSSelectorFromString(@"refreshLockedAirport:error:"));
    IMP cacheIMP = method_getImplementation(cacheMethod);
    IMP refreshIMP = method_getImplementation(refreshMethod);
    dispatch_semaphore_t entered = dispatch_semaphore_create(0);
    dispatch_semaphore_t release = dispatch_semaphore_create(0);
    dispatch_group_t requests = dispatch_group_create();
    __block NSInteger calls = 0;
    IMP mockCache = imp_implementationWithBlock(^NSURL *(id receiver, NSString *airport) {
        return cacheURL;
    });
    IMP mockRefresh =
        imp_implementationWithBlock(^BOOL(id receiver, NSString *airport, NSError **error) {
            @synchronized(store) {
                calls++;
            }
            dispatch_semaphore_signal(entered);
            dispatch_semaphore_wait(release, dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC));
            return YES;
        });
    method_setImplementation(cacheMethod, mockCache);
    method_setImplementation(refreshMethod, mockRefresh);
    dispatch_group_async(requests, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        [store refreshAirport:@"ICN" error:NULL];
    });
    BOOL started =
        dispatch_semaphore_wait(entered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0;
    dispatch_semaphore_t secondDone = dispatch_semaphore_create(0);
    dispatch_group_async(requests, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
        [store refreshAirport:@"ICN" error:NULL];
        dispatch_semaphore_signal(secondDone);
    });
    BOOL reused =
        dispatch_semaphore_wait(secondDone, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0;
    dispatch_semaphore_signal(release);
    dispatch_semaphore_signal(release);
    dispatch_group_wait(requests, DISPATCH_TIME_FOREVER);
    method_setImplementation(cacheMethod, cacheIMP);
    method_setImplementation(refreshMethod, refreshIMP);
    imp_removeBlock(mockCache);
    imp_removeBlock(mockRefresh);
    [NSFileManager.defaultManager removeItemAtPath:directory error:NULL];
    return started && reused && calls == 1;
}

static BOOL VerifyRefreshWithoutHostFrames(Class principal, Class store) {

    Method rowsMethod = class_getClassMethod(store, @selector(rowsForLocation:now:));
    Method availabilityMethod = class_getClassMethod(store, @selector(availabilityForAirport:));
    IMP originalRows = method_getImplementation(rowsMethod);
    IMP originalAvailability = method_getImplementation(availabilityMethod);
    __block NSArray *rows = @[];
    IMP mockRows = imp_implementationWithBlock(^id(id receiver, id location, id now) {
        return rows;
    });
    IMP mockAvailability = imp_implementationWithBlock(^NSInteger(id receiver, id airport) {
        return DBFlightAvailabilityLoading;
    });
    method_setImplementation(rowsMethod, mockRows);
    method_setImplementation(availabilityMethod, mockAvailability);
    ScreenSaverView *saver = [[principal alloc] initWithFrame:NSMakeRect(0, 0, 800, 450)
                                                    isPreview:YES];
    DBBoardView *board = (DBBoardView *)saver.subviews.firstObject;
    board.useSampleData = NO;
    board.locationCode = @"HND";
    [board tick];
    BOOL loading = [[board valueForKey:@"emptyMessageKey"] isEqual:@"data.loading"];
    rows = @[ @{@"flight" : @"NH 1"} ];
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:3];

    // ExtensionKit can retain the view without delivering animateOneFrame.
    // A completed cache refresh must still replace the initial loading frame.

    while (![[board valueForKey:@"rows"] count] && deadline.timeIntervalSinceNow > 0) {
        [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
    }
    BOOL refreshed = [[board valueForKey:@"rows"] count] == 1;
    [saver stopAnimation];
    rows = @[];
    [NSRunLoop.currentRunLoop runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.2]];
    BOOL stopped = [[board valueForKey:@"rows"] count] == 1;
    method_setImplementation(rowsMethod, originalRows);
    method_setImplementation(availabilityMethod, originalAvailability);
    imp_removeBlock(mockRows);
    imp_removeBlock(mockAvailability);

    if (!loading || !refreshed || !stopped) {
        fprintf(stderr, "Host callback recovery: loading=%d refreshed=%d stopped=%d\n", loading,
                refreshed, stopped);
    }
    return loading && refreshed && stopped;
}

int main(int argc, const char *argv[]) {

    @autoreleasepool {
        if (argc != 2) {
            return 2;
        }
        [NSApplication sharedApplication];
        NSBundle *bundle = [NSBundle bundleWithPath:[NSString stringWithUTF8String:argv[1]]];
        NSError *error = nil;

        if (![bundle loadAndReturnError:&error]) {
            fprintf(stderr, "Could not load the screen saver bundle: %s\n",
                    error.localizedDescription.UTF8String);
            return 1;
        }
        NSString *icon = bundle.infoDictionary[@"CFBundleIconFile"];
        NSString *iconPath = [bundle pathForResource:icon ofType:@"icns"];

        if (!iconPath || ![[NSImage alloc] initWithContentsOfFile:iconPath].valid) {
            return 1;
        }
        Class principal = bundle.principalClass;

        if (![principal isSubclassOfClass:ScreenSaverView.class]) {
            return 1;
        }
        ScreenSaverView *preview = [[principal alloc] initWithFrame:NSMakeRect(0, 0, 800, 450)
                                                          isPreview:YES];
        [preview startAnimation];
        [preview animateOneFrame];
        NSWindow *sheet = preview.configureSheet;

        if (!preview.hasConfigureSheet || !sheet || preview.configureSheet != sheet ||
            preview.subviews.count != 1) {
            return 1;
        }

        if (![[sheet.contentView viewWithTag:301] isEnabled]) {
            return 1;
        }
        DBBoardView *board = (DBBoardView *)preview.subviews.firstObject;
        NSWindow *editor = [board settingsWindowWithTarget:nil action:NULL];
        NSSecureTextField *token = [editor.contentView viewWithTag:202];

        if (!token.enabled || !token.editable || !token.selectable ||
            !token.acceptsFirstResponder) {
            return 1;
        }

        if (!VerifyAPIKeyShortcuts(token)) {
            fprintf(stderr, "API key paste/select-all shortcuts failed.\n");
            return 1;
        }

        if (![[editor.contentView viewWithTag:207] isEnabled]) {
            return 1;
        }
        NSRect liveFrame = board.frame;
        NSString *snapshotPath = [NSTemporaryDirectory()
            stringByAppendingPathComponent:[NSString stringWithFormat:@"departure-snapshot-%@.png",
                                                                      NSUUID.UUID.UUIDString]];
        __block NSUInteger frameChanges = 0;
        board.postsFrameChangedNotifications = YES;
        id observer =
            [NSNotificationCenter.defaultCenter addObserverForName:NSViewFrameDidChangeNotification
                                                            object:board
                                                             queue:nil
                                                        usingBlock:^(NSNotification *notification) {
                                                            frameChanges++;
                                                        }];
        BOOL snapshotSaved = [board writeSnapshot:snapshotPath size:NSMakeSize(1280, 720)];
        [NSNotificationCenter.defaultCenter removeObserver:observer];

        if (!snapshotSaved || !NSEqualRects(board.frame, liveFrame) || frameChanges != 0) {
            fprintf(stderr, "Snapshot check: saved=%d frame changes=%lu\n", snapshotSaved,
                    (unsigned long)frameChanges);
            return 1;
        }
        [NSFileManager.defaultManager removeItemAtPath:snapshotPath error:NULL];
        Class store = NSClassFromString(@"LiveFlightStore");
        NSDictionary *flight = @{
            @"number" : @"KE 703",
            @"status" : @"Boarding",
            @"departure" :
                @{@"scheduledTime" : @{@"utc" : @"2026-11-09 02:35Z"}, @"gate" : NSNull.null},
            @"arrival" : @{@"airport" : @{@"iata" : @"NRT", @"municipalityName" : @"Tokyo"}}
        };
        NSDictionary *snapshot = [store normalizeDepartures:@{
            @"departures" : @[ flight, flight ]
        }
                                                    airport:@"ICN"];

        if ([snapshot[@"flights"] count] != 1 ||
            ![snapshot[@"flights"][0][@"scheduledUtc"] isEqual:@"2026-11-09T02:35:00Z"] ||
            ![snapshot[@"flights"][0][@"gate"] isEqual:@""]) {
            return 1;
        }
        NSMutableDictionary *shared = [flight mutableCopy];
        shared[@"number"] = @"DL 7951";
        shared[@"codeshareStatus"] = @"IsCodeshared";
        snapshot = [store normalizeDepartures:@{
            @"departures" : @[ flight, shared ]
        }
                                      airport:@"ICN"];

        if ([snapshot[@"flights"] count] != 1 ||
            [snapshot[@"flights"][0][@"variants"] count] != 2) {
            return 1;
        }
        NSMutableDictionary *operating = [flight mutableCopy];
        operating[@"codeshareStatus"] = @"IsOperator";
        operating[@"departure"] =
            @{@"scheduledTime" : @{@"utc" : @"2026-11-09 02:35Z"},
              @"gate" : @"21"};
        NSMutableDictionary *mislabelledAlias = [operating mutableCopy];
        mislabelledAlias[@"number"] = @"DL 7951";
        snapshot = [store normalizeDepartures:@{
            @"departures" : @[ operating, mislabelledAlias ]
        }
                                      airport:@"ICN"];

        if ([snapshot[@"flights"] count] != 1 ||
            [snapshot[@"flights"][0][@"variants"] count] != 2) {
            return 1;
        }
        NSMutableDictionary *separateFlight = [operating mutableCopy];
        separateFlight[@"number"] = @"NH 100";
        separateFlight[@"departure"] =
            @{@"scheduledTime" : @{@"utc" : @"2026-11-09 02:35Z"},
              @"gate" : @"22"};
        snapshot = [store normalizeDepartures:@{
            @"departures" : @[ operating, separateFlight, shared ]
        }
                                      airport:@"ICN"];

        if ([snapshot[@"flights"] count] != 2) {
            return 1;
        }

        if (!VerifyAirportAdapters(board) || !VerifyCompactScale(board) || !VerifyAirlineLogos() ||
            !VerifySystemFontScaling() || !VerifyDiagnosticPrivacy() ||
            !VerifyAvailabilityStates(store) || !VerifySnapshotConfiguration(board) ||
            !VerifySharedRowsCache(store) || !VerifyDistinctLocationLabels(store) ||
            !VerifyMissingFieldText() || !VerifyContentDrivenRendering(board, store) ||
            !VerifyFlapTimer(board) || !VerifySharedRefreshLock(store) ||
            !VerifyProviderRequestCoalescing(store) ||
            !VerifyRefreshWithoutHostFrames(principal, store)) {
            return 1;
        }
        [preview stopAnimation];
        puts("The native screen saver loads, animates and creates its settings sheet.");
    }
    return 0;
}
