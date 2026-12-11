#import <AppKit/AppKit.h>

// Shows DiaTweaks' own Settings (Home, Patches, every tweak page, and the alerts they raise) in Simplified Chinese.
// Nothing changes until DPInstallChinese runs, so tests, the manifest and the CLI keep seeing the English.
// Translation happens only on screen: keys, titles in DPPatch, sorting and search keep their English.
void DPInstallChinese(void);
BOOL DPChineseOn(void);

// The Chinese for English the code shows, or the English itself when there is none.
NSString *DPL(NSString *english);
// Translates root and every view under it.
void DPLocalizeView(NSView *root);
// Lets the Patches search find tweaks by their Chinese titles and details too.
void DPLocalizeSearch(NSView *content);

NSDictionary<NSString *, NSString *> *DPChineseStrings(void);
NSArray<NSArray<NSString *> *> *DPChinesePatterns(void);
