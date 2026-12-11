#import "Settings/Settings.h"
#import "Settings/Chinese.h"

static BOOL DPChinese;
// Set while this file changes a view itself, so its own setter hooks let the change through as it is.
static BOOL DPTranslating;

BOOL DPChineseOn(void) { return DPChinese; }

#pragma mark - Lookup

@interface DPChinesePattern : NSObject
@property (nonatomic, strong) NSRegularExpression *regex;
@property (nonatomic, copy) NSArray<NSNumber *> *slots;  // The placeholder number each capture group fills.
@property (nonatomic, copy) NSString *chinese;
@property (nonatomic) NSUInteger fixed;  // How much of the English is fixed text, to try the most specific pattern first.
@end

@implementation DPChinesePattern
@end

static NSRegularExpression *DPSlotRegex(void) {
    static NSRegularExpression *slot;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ slot = [NSRegularExpression regularExpressionWithPattern:@"\\{(\\d)\\}" options:0 error:NULL]; });
    return slot;
}

static NSArray<DPChinesePattern *> *DPCompiledPatterns(void) {
    static NSArray<DPChinesePattern *> *compiled;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<DPChinesePattern *> *list = [NSMutableArray new];
        for (NSArray<NSString *> *pair in DPChinesePatterns()) {
            NSString *english = pair[0];
            NSMutableString *regex = [NSMutableString stringWithString:@"^"];
            NSMutableArray<NSNumber *> *slots = [NSMutableArray new];
            __block NSUInteger at = 0, fixed = 0;
            [DPSlotRegex() enumerateMatchesInString:english options:0 range:NSMakeRange(0, english.length)
                                         usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
                NSString *text = [english substringWithRange:NSMakeRange(at, match.range.location - at)];
                [regex appendString:[NSRegularExpression escapedPatternForString:text]];
                [regex appendString:@"(.+?)"];
                [slots addObject:@([english substringWithRange:[match rangeAtIndex:1]].integerValue)];
                fixed += text.length;
                at = NSMaxRange(match.range);
            }];
            NSString *rest = [english substringFromIndex:at];
            [regex appendString:[NSRegularExpression escapedPatternForString:rest]];
            [regex appendString:@"$"];
            DPChinesePattern *pattern = [DPChinesePattern new];
            // A placeholder stays on one line, so an alert's lines are matched one at a time.
            pattern.regex = [NSRegularExpression regularExpressionWithPattern:regex options:0 error:NULL];
            pattern.slots = slots;
            pattern.chinese = pair[1];
            pattern.fixed = fixed + rest.length;
            if (pattern.regex) [list addObject:pattern];
        }
        // "Replace All changes {1}. It also resets {2}…" has to win over "Replace All changes {1}. Your local…".
        [list sortWithOptions:NSSortStable usingComparator:^NSComparisonResult(DPChinesePattern *a, DPChinesePattern *b) {
            if (a.fixed == b.fixed) return NSOrderedSame;
            return a.fixed > b.fixed ? NSOrderedAscending : NSOrderedDescending;
        }];
        compiled = list;
    });
    return compiled;
}

static BOOL DPHasLatin(NSString *text) {
    static NSCharacterSet *latin;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ latin = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"]; });
    return [text rangeOfCharacterFromSet:latin].location != NSNotFound;
}

static NSString *DPTranslate(NSString *text, int depth);

// Translates each piece of text between separators, or returns nil when no piece has a translation.
static NSString *DPTranslatePieces(NSString *text, NSString *separator, NSString *joiner, int depth) {
    NSArray<NSString *> *pieces = [text componentsSeparatedByString:separator];
    if (pieces.count < 2) return nil;
    BOOL changed = NO;
    NSMutableArray<NSString *> *translated = [NSMutableArray arrayWithCapacity:pieces.count];
    for (NSString *piece in pieces) {
        NSString *chinese = DPTranslate(piece, depth + 1);
        changed |= ![chinese isEqualToString:piece];
        [translated addObject:chinese];
    }
    return changed ? [translated componentsJoinedByString:joiner] : nil;
}

// What fills a placeholder is often a tweak's title, or a list of them.
static NSString *DPTranslateFill(NSString *text, int depth) {
    NSString *chinese = DPTranslate(text, depth + 1);
    if (![chinese isEqualToString:text]) return chinese;
    return DPTranslatePieces(text, @", ", @"、", depth) ?: text;
}

static NSString *DPFill(NSString *template, NSDictionary<NSNumber *, NSString *> *values) {
    NSMutableString *filled = [NSMutableString new];
    __block NSUInteger at = 0;
    [DPSlotRegex() enumerateMatchesInString:template options:0 range:NSMakeRange(0, template.length)
                                 usingBlock:^(NSTextCheckingResult *match, NSMatchingFlags flags, BOOL *stop) {
        [filled appendString:[template substringWithRange:NSMakeRange(at, match.range.location - at)]];
        NSString *value = values[@([template substringWithRange:[match rangeAtIndex:1]].integerValue)];
        [filled appendString:value ?: [template substringWithRange:match.range]];
        at = NSMaxRange(match.range);
    }];
    [filled appendString:[template substringFromIndex:at]];
    return filled;
}

static NSString *DPTranslate(NSString *text, int depth) {
    if (!text.length || depth > 4 || !DPHasLatin(text)) return text;
    NSDictionary<NSString *, NSString *> *strings = DPChineseStrings();
    NSString *exact = strings[text];
    if (exact) return exact;
    NSString *trimmed = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (trimmed.length && trimmed.length < text.length && strings[trimmed])
        return [text stringByReplacingOccurrencesOfString:trimmed withString:strings[trimmed]];
    for (DPChinesePattern *pattern in DPCompiledPatterns()) {
        NSTextCheckingResult *match = [pattern.regex firstMatchInString:text options:0 range:NSMakeRange(0, text.length)];
        if (!match) continue;
        NSMutableDictionary<NSNumber *, NSString *> *values = [NSMutableDictionary new];
        for (NSUInteger i = 0; i < pattern.slots.count; i++)
            values[pattern.slots[i]] = DPTranslateFill([text substringWithRange:[match rangeAtIndex:i + 1]], depth);
        return DPFill(pattern.chinese, values);
    }
    // Lines of an alert, and the "Kind · Status" and "Title · Title" notes under tweaks.
    return DPTranslatePieces(text, @"\n", @"\n", depth) ?: DPTranslatePieces(text, @" · ", @" · ", depth) ?: text;
}

NSString *DPL(NSString *english) {
    if (!DPChinese || ![english isKindOfClass:NSString.class] || !english.length) return english;
    if (!NSThread.isMainThread) return DPTranslate(english, 0);
    static NSMutableDictionary<NSString *, NSString *> *cache;
    if (!cache) cache = [NSMutableDictionary new];
    NSString *cached = cache[english];
    if (cached) return cached;
    NSString *chinese = DPTranslate(english, 0);
    if (cache.count > 4096) [cache removeAllObjects];
    cache[english] = chinese;
    return chinese;
}

#pragma mark - Views

static BOOL DPInPane(NSView *view) {
    for (NSView *up = view; up; up = up.superview)
        if ([up isKindOfClass:DPPaneView.class]) return YES;
    return NO;
}

// Keeps the English for DPEnglishText, so code that finds a label by its title still can.
static void DPRemember(NSTextField *field, NSString *english, NSString *shown) {
    id kept = [shown isEqualToString:english] ? nil : english;
    objc_setAssociatedObject(field, @selector(DPEnglishText), kept, OBJC_ASSOCIATION_COPY_NONATOMIC);
}

static NSAttributedString *DPTranslateRich(NSAttributedString *rich) {
    NSMutableAttributedString *translated = [rich mutableCopy];
    __block BOOL changed = NO;
    // Back to front, so replacing a run leaves the ones still to come where they were.
    [rich enumerateAttributesInRange:NSMakeRange(0, rich.length) options:NSAttributedStringEnumerationReverse
                          usingBlock:^(NSDictionary<NSAttributedStringKey, id> *attributes, NSRange range, BOOL *stop) {
        NSString *text = [rich.string substringWithRange:range];
        NSString *chinese = DPL(text);
        if ([chinese isEqualToString:text]) chinese = DPTranslatePieces(text, @", ", @"、", 0) ?: text;
        if ([chinese isEqualToString:text]) return;
        [translated replaceCharactersInRange:range withString:chinese];
        changed = YES;
    }];
    return changed ? translated : nil;
}

static void DPLocalizeField(NSTextField *field) {
    if (field.isEditable) return;
    NSString *text = field.stringValue;
    if (!text.length) return;
    NSAttributedString *rich = field.attributedStringValue;
    NSRange run = NSMakeRange(0, rich.length);
    if (rich.length) [rich attributesAtIndex:0 longestEffectiveRange:&run inRange:NSMakeRange(0, rich.length)];
    // Setting stringValue would flatten a label whose runs differ, like a shortcut clash with its titles in red.
    if (run.length < rich.length) {
        NSAttributedString *chinese = DPTranslateRich(rich);
        if (chinese) field.attributedStringValue = chinese;
        return;
    }
    NSString *chinese = DPL(text);
    if ([chinese isEqualToString:text]) return;
    field.stringValue = chinese;
    DPRemember(field, text, chinese);
}

// Leaves the menu's own title alone: Chat Model finds its picker by it.
static void DPLocalizeMenu(NSMenu *menu) {
    for (NSMenuItem *item in menu.itemArray) {
        NSString *chinese = DPL(item.title);
        if (chinese.length && ![chinese isEqualToString:item.title]) item.title = chinese;
        if (item.submenu) DPLocalizeMenu(item.submenu);
    }
}

static void DPLocalizeButton(NSButton *button) {
    if ([button isKindOfClass:NSPopUpButton.class]) {
        NSPopUpButton *picker = (NSPopUpButton *)button;
        DPLocalizeMenu(picker.menu);
        [picker synchronizeTitleAndSelectedItem];
        return;
    }
    NSString *title = DPL(button.title);
    if (title.length && ![title isEqualToString:button.title]) button.title = title;
    NSString *alternate = DPL(button.alternateTitle);
    if (alternate.length && ![alternate isEqualToString:button.alternateTitle]) button.alternateTitle = alternate;
}

static void DPLocalizeSegments(NSSegmentedControl *segments) {
    for (NSInteger i = 0; i < segments.segmentCount; i++) {
        NSString *label = [segments labelForSegment:i], *chinese = DPL(label);
        if (chinese.length && ![chinese isEqualToString:label]) [segments setLabel:chinese forSegment:i];
        NSString *tip = [segments toolTipForSegment:i], *chineseTip = DPL(tip);
        if (chineseTip.length && ![chineseTip isEqualToString:tip]) [segments setToolTip:chineseTip forSegment:i];
    }
}

static void DPLocalizeOne(NSView *view) {
    if ([view isKindOfClass:NSTextField.class]) {
        NSTextField *field = (NSTextField *)view;
        DPLocalizeField(field);
        NSString *placeholder = DPL(field.placeholderString);
        if (placeholder.length && ![placeholder isEqualToString:field.placeholderString]) field.placeholderString = placeholder;
    } else if ([view isKindOfClass:NSButton.class]) {
        DPLocalizeButton((NSButton *)view);
    } else if ([view isKindOfClass:NSSegmentedControl.class]) {
        DPLocalizeSegments((NSSegmentedControl *)view);
    }
    NSString *tip = DPL(view.toolTip);
    if (tip.length && ![tip isEqualToString:view.toolTip]) view.toolTip = tip;
}

static void DPLocalizeTree(NSView *view) {
    DPLocalizeOne(view);
    for (NSView *sub in view.subviews) DPLocalizeTree(sub);
}

void DPLocalizeView(NSView *root) {
    if (!DPChinese || !root || !NSThread.isMainThread) return;
    BOOL was = DPTranslating;
    DPTranslating = YES;
    DPLocalizeTree(root);
    DPTranslating = was;
}

void DPLocalizeSearch(NSView *content) {
    if (!DPChinese || ![content isKindOfClass:DPOverviewView.class]) return;
    NSMapTable<NSView *, NSString *> *texts = ((DPOverviewView *)content).searchText;
    for (NSView *row in texts.keyEnumerator.allObjects) {
        NSString *english = [texts objectForKey:row];
        if (![english isKindOfClass:NSString.class]) continue;
        NSMutableString *search = [english mutableCopy];
        NSString *whole = DPL(english);
        if (![whole isEqualToString:english]) [search appendFormat:@" %@", whole];
        // A row's search text holds the English title and detail of every tweak under it.
        for (NSUInteger i = 0; i < DPPatchCount; i++) {
            DPPatch *patch = DPPatches[i];
            if (patch->title.length && [english containsString:patch->title])
                [search appendFormat:@" %@ %@", DPL(patch->title), DPL(patch->detail ?: @"")];
            const DPFolderSpec *folder = DPFolderSpecNamed(patch->group);
            if (folder && [english containsString:folder->title]) [search appendFormat:@" %@ %@", DPL(folder->title), DPL(folder->detail)];
        }
        if ([english containsString:@" experimental"]) [search appendFormat:@" %@", DPL(@"Experimental")];
        [texts setObject:search forKey:row];
    }
}

#pragma mark - Hooks

static void DPLocalizeControl(NSView *view) {
    BOOL was = DPTranslating;
    DPTranslating = YES;
    DPLocalizeOne(view);
    DPTranslating = was;
}

// Settings builds its rows before they're on screen, so a control is translated as it joins a pane in a window.
#define DP_CHINESE_MOVE_HOOK(name)                                         \
    static void name(NSView *self, SEL _cmd) {                             \
        DPCallOriginal(name, self);                                        \
        if (self.window && DPInPane(self)) DPLocalizeControl(self);       \
    }

DP_CHINESE_MOVE_HOOK(DPChinese_fieldMoved)
DP_CHINESE_MOVE_HOOK(DPChinese_buttonMoved)
DP_CHINESE_MOVE_HOOK(DPChinese_pickerMoved)
DP_CHINESE_MOVE_HOOK(DPChinese_segmentsMoved)

// And again whenever the code changes its text while it's there.
static void DPChinese_setStringValue(NSTextField *self, SEL _cmd, NSString *value) {
    BOOL ours = !DPTranslating && NSThread.isMainThread && [value isKindOfClass:NSString.class] && value.length && !self.isEditable && DPInPane(self);
    NSString *shown = ours ? DPL(value) : value;
    DPCallOriginal(DPChinese_setStringValue, self, shown);
    if (ours) DPRemember(self, value, shown);
}

static void DPChinese_setAttributedStringValue(NSTextField *self, SEL _cmd, NSAttributedString *value) {
    BOOL ours = !DPTranslating && NSThread.isMainThread && [value isKindOfClass:NSAttributedString.class] && value.length && !self.isEditable && DPInPane(self);
    NSAttributedString *shown = ours ? (DPTranslateRich(value) ?: value) : value;
    DPCallOriginal(DPChinese_setAttributedStringValue, self, shown);
}

static void DPChinese_setTitle(NSButton *self, SEL _cmd, NSString *title) {
    BOOL ours = !DPTranslating && NSThread.isMainThread && [title isKindOfClass:NSString.class] && title.length
                && ![self isKindOfClass:NSPopUpButton.class] && DPInPane(self);
    DPCallOriginal(DPChinese_setTitle, self, ours ? DPL(title) : title);
}

// A hover hint keeps its English, so the code that sets it again sees what it set; only the popover shows Chinese.
static void DPChinese_showHint(NSObject *self, SEL _cmd) {
    NSView *view = [self valueForKey:@"view"];
    NSString *text = [self valueForKey:@"text"];
    NSString *chinese = [view isKindOfClass:NSView.class] && DPInPane(view) ? DPL(text) : text;
    if (!text || [chinese isEqualToString:text]) {
        DPCallOriginal(DPChinese_showHint, self);
        return;
    }
    [self setValue:chinese forKey:@"text"];
    DPCallOriginal(DPChinese_showHint, self);
    [self setValue:text forKey:@"text"];
}

// Alerts only count as Settings' own while a DiaTweaks pane is showing in the window they belong to.
static BOOL DPPaneShownIn(NSWindow *window) {
    if (!window.contentView) return NO;
    return DPFindView(window.contentView, ^BOOL(NSView *view) {
        return [view isKindOfClass:DPPaneView.class] && !view.hiddenOrHasHiddenAncestor;
    }) != nil;
}

static void DPLocalizeAlert(NSAlert *alert) {
    BOOL was = DPTranslating;
    DPTranslating = YES;
    NSString *message = DPL(alert.messageText), *information = DPL(alert.informativeText);
    if (message && ![message isEqualToString:alert.messageText]) alert.messageText = message;
    if (information && ![information isEqualToString:alert.informativeText]) alert.informativeText = information;
    // With no buttons NSAlert adds an English OK of its own.
    if (!alert.buttons.count) [alert addButtonWithTitle:DPL(@"OK")];
    for (NSButton *button in alert.buttons) DPLocalizeButton(button);
    if (alert.accessoryView) DPLocalizeTree(alert.accessoryView);
    DPTranslating = was;
}

static NSModalResponse DPChinese_alertRunModal(NSAlert *self, SEL _cmd) {
    if (DPPaneShownIn(NSApp.keyWindow)) DPLocalizeAlert(self);
    return DPCallOriginal(DPChinese_alertRunModal, self);
}

static void DPChinese_alertBeginSheet(NSAlert *self, SEL _cmd, NSWindow *window, void (^handler)(NSModalResponse)) {
    if (DPPaneShownIn(window)) DPLocalizeAlert(self);
    DPCallOriginal(DPChinese_alertBeginSheet, self, window, handler);
}

static void DPLocalizePanel(NSSavePanel *panel) {
    NSString *message = DPL(panel.message), *prompt = DPL(panel.prompt);
    if (message.length && ![message isEqualToString:panel.message]) panel.message = message;
    if (prompt.length && ![prompt isEqualToString:panel.prompt]) panel.prompt = prompt;
}

#define DP_CHINESE_PANEL_HOOKS(run, sheet)                                                                \
    static NSModalResponse run(NSSavePanel *self, SEL _cmd) {                                             \
        if (DPPaneShownIn(NSApp.keyWindow)) DPLocalizePanel(self);                                        \
        return DPCallOriginal(run, self);                                                                 \
    }                                                                                                     \
    static void sheet(NSSavePanel *self, SEL _cmd, NSWindow *window, void (^handler)(NSModalResponse)) { \
        if (DPPaneShownIn(window)) DPLocalizePanel(self);                                                 \
        DPCallOriginal(sheet, self, window, handler);                                                     \
    }

DP_CHINESE_PANEL_HOOKS(DPChinese_saveRunModal, DPChinese_saveBeginSheet)
DP_CHINESE_PANEL_HOOKS(DPChinese_openRunModal, DPChinese_openBeginSheet)

// The Home and Patches rows that Settings adds to Dia's own sidebar.
static NSView *DPChinese_sidebarCell(id self, SEL _cmd, NSTableView *table, NSTableColumn *column, NSInteger row) {
    NSView *view = DPCallOriginal(DPChinese_sidebarCell, self, table, column, row);
    NSString *prefix = @"DiaPatchesCell.";
    if (![view isKindOfClass:NSTableCellView.class] || ![view.identifier hasPrefix:prefix]) return view;
    NSTextField *text = ((NSTableCellView *)view).textField;
    NSString *chinese = DPL([view.identifier substringFromIndex:prefix.length]);
    if (text && ![text.stringValue isEqualToString:chinese]) text.stringValue = chinese;
    return view;
}

void DPInstallChinese(void) {
    if (DPChinese) return;
    DPChinese = YES;
    DPHookClass(NSTextField.class, @selector(viewDidMoveToWindow), (IMP)DPChinese_fieldMoved);
    DPHookClass(NSButton.class, @selector(viewDidMoveToWindow), (IMP)DPChinese_buttonMoved);
    DPHookClass(NSPopUpButton.class, @selector(viewDidMoveToWindow), (IMP)DPChinese_pickerMoved);
    DPHookClass(NSSegmentedControl.class, @selector(viewDidMoveToWindow), (IMP)DPChinese_segmentsMoved);
    DPHookClass(NSTextField.class, @selector(setStringValue:), (IMP)DPChinese_setStringValue);
    DPHookClass(NSTextField.class, @selector(setAttributedStringValue:), (IMP)DPChinese_setAttributedStringValue);
    DPHookClass(NSButton.class, @selector(setTitle:), (IMP)DPChinese_setTitle);
    DPHook("DPHint", @selector(show), (IMP)DPChinese_showHint);
    DPHookClass(NSAlert.class, @selector(runModal), (IMP)DPChinese_alertRunModal);
    DPHookClass(NSAlert.class, @selector(beginSheetModalForWindow:completionHandler:), (IMP)DPChinese_alertBeginSheet);
    DPHookClass(NSSavePanel.class, @selector(runModal), (IMP)DPChinese_saveRunModal);
    DPHookClass(NSSavePanel.class, @selector(beginSheetModalForWindow:completionHandler:), (IMP)DPChinese_saveBeginSheet);
    DPHookClass(NSOpenPanel.class, @selector(runModal), (IMP)DPChinese_openRunModal);
    DPHookClass(NSOpenPanel.class, @selector(beginSheetModalForWindow:completionHandler:), (IMP)DPChinese_openBeginSheet);
    // After DPInstallSettings, so this runs outside its hook and sees the cells it makes.
    if (objc_getClass(DPDiaSettingsSidebar)) DPHook(DPDiaSettingsSidebar, @selector(tableView:viewForTableColumn:row:), (IMP)DPChinese_sidebarCell);
}
