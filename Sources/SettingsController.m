#import "ApplicationUpdates.h"
#import "BackgroundAgent.h"
#import "BoardViewInternal.h"
#import "DrawingSupport.h"
#import "InstallationGuide.h"
#import "LiveFlightStore.h"
#import "SettingsStore.h"

// Secure fields also live inside the system screen-saver host, whose menu may
// not provide Edit commands. Route the editing shortcuts to its field editor.
@interface DBAPIKeyField : NSSecureTextField
@end

@implementation DBAPIKeyField

- (void)textDidBeginEditing:(NSNotification *)notification {

    [super textDidBeginEditing:notification];

    if ([self.stringValue isEqual:DBStoredAPIKeyMask]) {
        [self.currentEditor selectAll:nil];
    }
}

- (BOOL)performKeyEquivalent:(NSEvent *)event {

    NSEventModifierFlags modifiers =
        event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
    NSText *editor = self.currentEditor;

    if (editor && (modifiers & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                                NSEventModifierFlagOption)) == NSEventModifierFlagCommand) {
        NSString *key = event.charactersIgnoringModifiers.lowercaseString;

        if ([key isEqual:@"a"]) {
            [editor selectAll:nil];
            return YES;
        }

        if ([key isEqual:@"v"]) {
            if ([editor.string isEqual:DBStoredAPIKeyMask]) {
                [editor selectAll:nil];
            }
            [editor paste:nil];
            return YES;
        }

        if ([key isEqual:@"x"]) {
            [editor cut:nil];
            return YES;
        }
    }
    return [super performKeyEquivalent:event];
}

@end

@interface DBSettingsDocumentView : NSView
@end

@implementation DBSettingsDocumentView

- (BOOL)isFlipped {

    return YES;
}

@end

@interface DBDesktopDisplayChoices : NSStackView
@end

@implementation DBDesktopDisplayChoices

- (NSInteger)tag {

    return 211;
}

@end

static NSTextField *DBSettingsLabel(NSString *text) {

    NSTextField *label = [NSTextField labelWithString:text];
    label.font = [NSFont systemFontOfSize:13];
    label.textColor = NSColor.secondaryLabelColor;
    return label;
}

static NSArray<NSView *> *DBSettingsRow(NSString *label, NSView *control) {

    if ([control isKindOfClass:NSControl.class]) {
        [(NSControl *)control setFont:[NSFont systemFontOfSize:13]];
    }

    if (label.length) {
        [control setAccessibilityLabel:label];
    }
    [control.heightAnchor constraintGreaterThanOrEqualToConstant:28].active = YES;
    return @[ DBSettingsLabel(label), control ];
}

static NSView *DBSettingsGrid(NSArray<NSArray<NSView *> *> *rows) {

    NSGridView *grid = [NSGridView gridViewWithViews:rows];
    grid.rowSpacing = 12;
    grid.columnSpacing = 18;
    grid.yPlacement = NSGridCellPlacementCenter;
    grid.xPlacement = NSGridCellPlacementFill;
    [grid columnAtIndex:0].width = 128;
    [grid columnAtIndex:0].xPlacement = NSGridCellPlacementLeading;
    return grid;
}

static NSView *DBSettingsGroup(NSString *heading, NSView *body) {

    NSBox *box = NSBox.new;
    box.boxType = NSBoxCustom;
    box.borderWidth = 1;
    box.borderColor = NSColor.separatorColor;
    box.fillColor = NSColor.controlBackgroundColor;
    box.cornerRadius = 10;
    box.contentViewMargins = NSZeroSize;
    NSTextField *title = [NSTextField labelWithString:heading];
    title.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    [box.contentView addSubview:title];
    [box.contentView addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [title.topAnchor constraintEqualToAnchor:box.contentView.topAnchor constant:18],
        [title.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:20],
        [body.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:16],
        [body.leadingAnchor constraintEqualToAnchor:box.contentView.leadingAnchor constant:20],
        [body.trailingAnchor constraintEqualToAnchor:box.contentView.trailingAnchor constant:-20],
        [body.bottomAnchor constraintEqualToAnchor:box.contentView.bottomAnchor constant:-18]
    ]];
    return box;
}

@implementation DBBoardView (SettingsController)

- (NSWindow *)settingsWindowWithTarget:(id)target action:(SEL)action {

    NSScreen *screen = self.window.screen ?: NSScreen.mainScreen;
    NSSize visible = screen.visibleFrame.size;
    CGFloat width = MIN(720, MAX(620, visible.width - 64));
    CGFloat height = MIN(760, MAX(500, visible.height - 80));
    NSWindow *window =
        [[NSPanel alloc] initWithContentRect:NSMakeRect(0, 0, width, height)
                                   styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskResizable
                                     backing:NSBackingStoreBuffered

                                       defer:NO];
    window.title = DBUIString(@"settings.title");
    window.contentMinSize = NSMakeSize(620, 500);
    window.releasedWhenClosed = NO;
    window.preventsApplicationTerminationWhenModal = NO;
    NSView *root = window.contentView;
    NSDictionary *saved = DBSettingsStore.settings;
    NSPopUpButton *locations = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    locations.tag = 101;

    for (NSDictionary *location in DBLocations()) {
        [locations addItemWithTitle:DBUIString(location[@"displayNameKey"])];
        locations.lastItem.representedObject = location[@"code"];

        if ([location[@"code"] isEqual:self.locationCode]) {
            [locations selectItem:locations.lastItem];
        }
    }
    NSArray *options = @[
        @[ DBUIString(@"style.auto"), DBUIString(@"style.lcd"), DBUIString(@"style.flap") ],
        @[
            DBUIString(@"language.alternate"), DBUIString(@"language.native"),
            DBUIString(@"language.english")
        ],
        @[
            DBUIString(@"density.reference"), DBUIString(@"density.10"), DBUIString(@"density.12"),
            DBUIString(@"density.16")
        ]
    ];
    NSArray *values = @[
        @[ @"auto", @"lcd", @"flap" ], @[ @"alternate", @"native", @"english" ],
        @[ @0, @10, @12, @16 ]
    ];
    NSArray *current = @[ self.displayStyle, self.languageMode, @(self.density) ];
    NSMutableArray<NSPopUpButton *> *popups = NSMutableArray.new;

    for (NSInteger i = 0; i < 3; i++) {
        NSPopUpButton *popup = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
        popup.tag = 102 + i;
        [popup addItemsWithTitles:options[i]];

        for (NSInteger j = 0; j < popup.numberOfItems; j++) {
            [popup itemAtIndex:j].representedObject = values[i][j];

            if ([values[i][j] isEqual:current[i]]) {
                [popup selectItemAtIndex:j];
            }
        }
        [popups addObject:popup];
    }
    NSSlider *brightness = [NSSlider sliderWithValue:self.brightness
                                            minValue:.35
                                            maxValue:1
                                              target:nil
                                              action:NULL];
    brightness.tag = 105;
    NSButton *motion = [NSButton checkboxWithTitle:DBUIString(@"settings.reduceMotion")
                                            target:nil
                                            action:NULL];
    motion.tag = 106;
    motion.state = self.reducedMotion;
    NSPopUpButton *scale = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    scale.tag = 210;

    for (NSNumber *value in @[ @.5, @.65, @.75, @.85, @1.0 ]) {
        [scale addItemWithTitle:[NSString stringWithFormat:@"%.0f%%", value.doubleValue * 100]];
        scale.lastItem.representedObject = value;

        if (fabs(value.doubleValue - self.boardScale) < .001) {
            [scale selectItem:scale.lastItem];
        }
    }
    NSView *displayGroup =
        DBSettingsGroup(DBUIString(@"settings.groupDisplay"), DBSettingsGrid(@[
                            DBSettingsRow(DBUIString(@"settings.location"), locations),
                            DBSettingsRow(DBUIString(@"settings.language"), popups[1]),
                            DBSettingsRow(DBUIString(@"settings.style"), popups[0]),
                            DBSettingsRow(DBUIString(@"settings.density"), popups[2]),
                            DBSettingsRow(DBUIString(@"settings.boardScale"), scale),
                            DBSettingsRow(DBUIString(@"settings.brightness"), brightness),
                            DBSettingsRow(@"", motion)
                        ]));

    NSButton *desktop = [NSButton checkboxWithTitle:DBUIString(@"settings.desktop")
                                             target:nil
                                             action:NULL];
    desktop.tag = 204;
    desktop.state = [saved[@"desktopEnabled"] boolValue];
    NSMutableArray<NSView *> *displayChoices = NSMutableArray.new;

    for (NSScreen *display in NSScreen.screens) {
        NSString *title =
            [NSString stringWithFormat:@"%lu. %@", displayChoices.count + 1, display.localizedName];
        NSButton *choice = [NSButton checkboxWithTitle:title target:nil action:NULL];
        choice.identifier = [DBSettingsStore identifierForScreen:display];
        choice.state = [DBSettingsStore desktopIncludesScreen:display settings:saved];
        [displayChoices addObject:choice];
    }
    NSStackView *displays = [DBDesktopDisplayChoices stackViewWithViews:displayChoices];
    displays.orientation = NSUserInterfaceLayoutOrientationVertical;
    displays.alignment = NSLayoutAttributeLeading;
    displays.spacing = 8;
    NSView *displaySelection =
        DBSettingsGrid(@[ DBSettingsRow(DBUIString(@"settings.desktopDisplays"), displays) ]);
    NSButton *spaces = [NSButton checkboxWithTitle:DBUIString(@"settings.showAllSpaces")
                                            target:nil
                                            action:NULL];
    spaces.tag = 209;
    spaces.state = !saved[@"showAllSpaces"] || [saved[@"showAllSpaces"] boolValue];
    NSButton *login = [NSButton checkboxWithTitle:DBUIString(@"settings.launchAtLogin")
                                           target:nil
                                           action:NULL];
    login.tag = 208;
    login.state = [saved[@"launchAtLogin"] boolValue];
    NSButton *wallpaper = [NSButton buttonWithTitle:DBUIString(@"settings.setWallpaper")
                                             target:target
                                             action:@selector(applyWallpaper:)];
    wallpaper.bezelStyle = NSBezelStyleRounded;
    wallpaper.tag = 207;
    NSButton *saver = [NSButton buttonWithTitle:DBUIString(@"menu.screensaver")
                                         target:target
                                         action:@selector(openScreenSaverSettings:)];
    saver.bezelStyle = NSBezelStyleRounded;
    NSStackView *desktopActions = [NSStackView stackViewWithViews:@[ wallpaper, saver ]];
    desktopActions.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    desktopActions.spacing = 10;
    NSStackView *desktopOptions = [NSStackView
        stackViewWithViews:@[ desktop, displaySelection, spaces, login, desktopActions ]];
    desktopOptions.orientation = NSUserInterfaceLayoutOrientationVertical;
    desktopOptions.alignment = NSLayoutAttributeLeading;
    desktopOptions.spacing = 14;
    NSView *desktopGroup = DBSettingsGroup(DBUIString(@"settings.groupDesktop"), desktopOptions);

    NSPopUpButton *refresh = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    refresh.tag = 206;

    for (NSNumber *interval in @[ @60, @300, @900, @3600, @21600 ]) {
        [refresh addItemWithTitle:DBUIString([NSString stringWithFormat:@"refresh.%@", interval])];
        refresh.lastItem.representedObject = interval;

        if (interval.integerValue ==
            (saved[@"refreshInterval"] ? [saved[@"refreshInterval"] integerValue] : 300)) {
            [refresh selectItem:refresh.lastItem];
        }
    }
    NSPopUpButton *source = [[NSPopUpButton alloc] initWithFrame:NSZeroRect pullsDown:NO];
    source.tag = 203;
    [source addItemsWithTitles:@[ DBUIString(@"data.live"), DBUIString(@"data.sample") ]];
    [source selectItemAtIndex:self.useSampleData ? 1 : 0];
    NSSecureTextField *apiKey = [[DBAPIKeyField alloc] initWithFrame:NSZeroRect];
    apiKey.tag = 202;
    apiKey.placeholderString = DBUIString(@"settings.apiKeyHint");
    BOOL keySaved = [saved[@"hasAPIKey"] boolValue];

    if (keySaved) {
        apiKey.stringValue = DBStoredAPIKeyMask;
    }
    NSTextField *provider = DBSettingsLabel(@"AeroDataBox · RapidAPI");
    NSDictionary *snapshot = [LiveFlightStore cachedSnapshotForAirport:self.locationCode];
    NSString *updated = snapshot[@"fetchedAt"] ?: DBUIString(@"settings.neverUpdated");
    NSDate *date = [NSISO8601DateFormatter.new dateFromString:updated];

    if (!date) {
        NSISO8601DateFormatter *formatter = NSISO8601DateFormatter.new;
        formatter.formatOptions |= NSISO8601DateFormatWithFractionalSeconds;
        date = [formatter dateFromString:updated];
    }

    if (date) {
        updated = DBTime(date, self.location, @"dd MMM yyyy, HH:mm z");
    }
    NSInteger failure =
        self.useSampleData ? 0 : [LiveFlightStore refreshFailureStatusForAirport:self.locationCode];
    NSString *issue = failure == 401   ? @"settings.apiAuthenticationFailed"
                      : failure == 403 ? @"settings.apiSubscriptionRequired"
                      : failure == 429 ? @"settings.apiRateLimited"
                                       : nil;
    NSTextField *lastUpdate = DBSettingsLabel(
        self.useSampleData ? DBUIString(@"data.sample")
        : issue            ? DBUIString(issue)
                : [NSString stringWithFormat:DBUIString(@"settings.lastUpdate"), updated]);
    lastUpdate.textColor = issue ? NSColor.systemOrangeColor : NSColor.secondaryLabelColor;
    lastUpdate.tag = 211;
    lastUpdate.maximumNumberOfLines = 0;
    lastUpdate.lineBreakMode = NSLineBreakByWordWrapping;
    lastUpdate.preferredMaxLayoutWidth = width - 236;
    [lastUpdate setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                         forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSString *failureDescription = [LiveFlightStore failureDescriptionForAirport:self.locationCode];

    if (failureDescription.length && !self.useSampleData) {
        lastUpdate.stringValue = failureDescription;
    }
    NSButton *check = [NSButton buttonWithTitle:DBUIString(@"settings.checkConnection")
                                         target:self
                                         action:@selector(checkAPIConnection:)];
    check.tag = 212;
    NSTextField *keyNote =
        DBSettingsLabel(DBUIString(keySaved ? @"settings.apiKeySaved" : @"settings.apiKeyMissing"));
    keyNote.maximumNumberOfLines = 0;
    keyNote.preferredMaxLayoutWidth = width - 236;
    [keyNote setContentCompressionResistancePriority:NSLayoutPriorityDefaultLow
                                      forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSView *dataGroup = DBSettingsGroup(
        DBUIString(@"settings.groupData"), DBSettingsGrid(@[
            DBSettingsRow(DBUIString(@"settings.data"), source),
            DBSettingsRow(DBUIString(@"settings.apiKey"), apiKey),
            DBSettingsRow(DBUIString(@"settings.refresh"), refresh),
            DBSettingsRow(DBUIString(@"settings.provider"), provider),
            DBSettingsRow(@"", lastUpdate), DBSettingsRow(@"", keyNote), DBSettingsRow(@"", check)
        ]));

    NSImageView *icon =
        [NSImageView imageViewWithImage:[NSImage imageNamed:NSImageNameApplicationIcon]];
    [icon.widthAnchor constraintEqualToConstant:44].active = YES;
    [icon.heightAnchor constraintEqualToConstant:44].active = YES;
    NSTextField *title = [NSTextField labelWithString:@"Departure Board"];
    title.font = [NSFont systemFontOfSize:24 weight:NSFontWeightSemibold];
    NSStackView *heading = [NSStackView
        stackViewWithViews:@[ title, DBSettingsLabel(DBUIString(@"settings.subtitle")) ]];
    heading.orientation = NSUserInterfaceLayoutOrientationVertical;
    heading.alignment = NSLayoutAttributeLeading;
    heading.spacing = 3;
    NSStackView *header = [NSStackView stackViewWithViews:@[ icon, heading ]];
    header.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    header.spacing = 14;
    header.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:header];
    NSScrollView *scroll = NSScrollView.new;
    scroll.hasVerticalScroller = YES;
    scroll.drawsBackground = NO;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:scroll];
    DBSettingsDocumentView *document = DBSettingsDocumentView.new;
    document.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.documentView = document;
    NSStackView *groups =
        [NSStackView stackViewWithViews:@[ displayGroup, desktopGroup, dataGroup ]];

    if ([NSApp.delegate conformsToProtocol:@protocol(DBUpdateSettingsProviding)]) {
        id<DBUpdateSettingsProviding> provider = (id<DBUpdateSettingsProviding>)NSApp.delegate;
        NSArray<NSView *> *controls = [provider updateSettingsControls];

        if (controls.count) {
            NSStackView *updates = [NSStackView stackViewWithViews:controls];
            updates.orientation = NSUserInterfaceLayoutOrientationVertical;
            updates.alignment = NSLayoutAttributeLeading;
            updates.spacing = 10;
            [groups addArrangedSubview:DBSettingsGroup(@"Updates", updates)];
        }
    }
    groups.orientation = NSUserInterfaceLayoutOrientationVertical;
    groups.alignment = NSLayoutAttributeLeading;
    groups.spacing = 16;
    groups.translatesAutoresizingMaskIntoConstraints = NO;
    [document addSubview:groups];

    for (NSView *group in groups.arrangedSubviews) {
        [group.widthAnchor constraintEqualToAnchor:groups.widthAnchor].active = YES;
    }
    NSButton *guide = [NSButton buttonWithTitle:DBUIString(@"menu.guide")
                                         target:self
                                         action:@selector(openInstallationGuide:)];
    guide.bezelStyle = NSBezelStyleRounded;
    NSButton *done = [NSButton buttonWithTitle:DBUIString(@"settings.apply")
                                        target:target
                                        action:action];
    done.bezelStyle = NSBezelStyleRounded;
    done.keyEquivalent = @"\r";
    done.tag = 205;
    guide.translatesAutoresizingMaskIntoConstraints = NO;
    done.translatesAutoresizingMaskIntoConstraints = NO;
    [root addSubview:guide];
    [root addSubview:done];
    [NSLayoutConstraint activateConstraints:@[
        [header.topAnchor constraintEqualToAnchor:root.topAnchor constant:24],
        [header.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:28],
        [scroll.topAnchor constraintEqualToAnchor:header.bottomAnchor constant:22],
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:done.topAnchor constant:-20],
        [document.widthAnchor constraintEqualToAnchor:scroll.contentView.widthAnchor],
        [groups.topAnchor constraintEqualToAnchor:document.topAnchor constant:2],
        [groups.leadingAnchor constraintEqualToAnchor:document.leadingAnchor constant:24],
        [groups.trailingAnchor constraintEqualToAnchor:document.trailingAnchor constant:-24],
        [groups.bottomAnchor constraintEqualToAnchor:document.bottomAnchor constant:-20],
        [done.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-24],
        [done.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-20],
        [guide.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:24],
        [guide.centerYAnchor constraintEqualToAnchor:done.centerYAnchor]
    ]];
    self.optionsWindow = window;
    return window;
}

- (void)openInstallationGuide:(id)sender {

    DBOpenInstallationGuide([NSBundle bundleForClass:self.class]);
}

- (void)checkAPIConnection:(NSButton *)button {

    NSWindow *window = button.window;
    NSTextField *field = [window.contentView viewWithTag:202];
    NSTextField *status = [window.contentView viewWithTag:211];
    NSString *key = field.stringValue;
    NSString *airport =
        [(NSPopUpButton *)[window.contentView viewWithTag:101] selectedItem].representedObject;
    NSError *error = nil;

    if (![DBSettingsStore saveSettings:DBSettingsStore.settings
                     replacementAPIKey:key
                                 error:&error]) {
        status.stringValue = error.localizedDescription;
        return;
    }
    field.stringValue =
        [DBSettingsStore.settings[@"hasAPIKey"] boolValue] ? DBStoredAPIKeyMask : @"";
    button.enabled = NO;
    status.stringValue = DBUIString(@"settings.checkingConnection");
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSError *failure = nil;
        BOOL success = [LiveFlightStore validateAPIKeyForAirport:airport error:&failure];
        NSString *description = [LiveFlightStore failureDescriptionForAirport:airport];
        dispatch_async(dispatch_get_main_queue(), ^{
            button.enabled = YES;
            status.textColor = success ? NSColor.secondaryLabelColor : NSColor.systemOrangeColor;
            status.stringValue = success ? DBUIString(@"settings.connectionSucceeded")
                : failure.code == 3 ? failure.localizedDescription
                : description.length ? description : failure.localizedDescription ?: DBUIString(@"data.unavailable");
            [self reloadSettings];
        });
    });
}

- (void)applySettingsFromWindow:(NSWindow *)window completion:(void (^)(BOOL saved))completion {

    NSView *v = window.contentView;
    NSMutableDictionary *saved = [DBSettingsStore.settings mutableCopy];
    saved[@"location"] = [(NSPopUpButton *)[v viewWithTag:101] selectedItem].representedObject;
    saved[@"style"] = [(NSPopUpButton *)[v viewWithTag:102] selectedItem].representedObject;
    saved[@"language"] = [(NSPopUpButton *)[v viewWithTag:103] selectedItem].representedObject;
    saved[@"density"] = [(NSPopUpButton *)[v viewWithTag:104] selectedItem].representedObject;
    saved[@"brightness"] = @([(NSSlider *)[v viewWithTag:105] doubleValue]);
    saved[@"reduceMotion"] = @([(NSButton *)[v viewWithTag:106] state] == NSControlStateValueOn);
    saved[@"sampleData"] = @([(NSPopUpButton *)[v viewWithTag:203] indexOfSelectedItem] == 1);
    saved[@"desktopEnabled"] = @([(NSButton *)[v viewWithTag:204] state] == NSControlStateValueOn);
    saved[@"refreshInterval"] =
        [(NSPopUpButton *)[v viewWithTag:206] selectedItem].representedObject;
    saved[@"launchAtLogin"] = @([(NSButton *)[v viewWithTag:208] state] == NSControlStateValueOn);
    saved[@"showAllSpaces"] = @([(NSButton *)[v viewWithTag:209] state] == NSControlStateValueOn);
    saved[@"boardScale"] = [(NSPopUpButton *)[v viewWithTag:210] selectedItem].representedObject;
    id storedExclusions = saved[@"desktopExcludedDisplays"];
    NSMutableArray *excluded = [storedExclusions isKindOfClass:NSArray.class]
                                   ? [storedExclusions mutableCopy]
                                   : NSMutableArray.new;
    NSStackView *displays = [v viewWithTag:211];

    for (NSButton *choice in displays.arrangedSubviews) {
        [excluded removeObject:choice.identifier];

        if (choice.state != NSControlStateValueOn) {
            [excluded addObject:choice.identifier];
        }
    }
    saved[@"desktopExcludedDisplays"] = excluded;
    NSButton *button = (NSButton *)[v viewWithTag:205];
    button.enabled = NO;
    button.title = DBUIString(@"settings.saving");
    [DBSettingsStore submitSettings:saved
                  replacementAPIKey:[(NSSecureTextField *)[v viewWithTag:202] stringValue]
                         completion:^(NSError *error) {
                             button.enabled = YES;
                             button.title = DBUIString(@"settings.apply");

                             if (error) {
                                 NSAlert *alert = NSAlert.new;
                                 alert.messageText = DBUIString(@"settings.saveFailed");
                                 alert.informativeText = error.localizedDescription;
                                 [alert runModal];
                                 completion(NO);
                                 return;
                             }
                             [self reloadSettings];

                             if ([NSBundle.mainBundle.bundleIdentifier
                                     isEqual:@"com.skyline23.departureboard"]) {
                                 [DBBackgroundAgent configure];

                                 if ([DBSettingsStore.settings[@"hasAPIKey"] boolValue] &&
                                     !self.useSampleData) {
                                     [LiveFlightStore refreshInBackground];
                                 }
                             }
                             completion(YES);
                         }];
}

@end
