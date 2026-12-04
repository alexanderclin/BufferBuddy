#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import "BBPreferences.h"

extern NSString *BBPolicyStatus(void);
extern BOOL BBCollecting(void);
extern void BBCollect(BOOL enabled);
extern NSString *BBLogSnapshot(void);

// These selectors are provided by YouTubeHeader's YTSettingsViewController
// and YTSettingsSectionItem on YouTube 19.03.2 and newer.
@interface UIViewController (BBYouTubeSettings)
- (void)pushViewController:(UIViewController *)controller;
@end

@interface NSObject (BBSettingsFactory)
+ (id)itemWithTitle:(NSString *)title titleDescription:(NSString *)description
    accessibilityIdentifier:(NSString *)identifier detailTextBlock:(id)detail
    selectBlock:(BOOL (^)(id cell, NSUInteger index))select;
@end

@interface BBSettingsController : UITableViewController
@end

@implementation BBSettingsController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"BufferBuddy";
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return BBSelectedPreset() == BBPresetCustom ? 5 : 3;
}

- (NSInteger)settingsSectionForDisplaySection:(NSInteger)section {
    return section == 0 || BBSelectedPreset() == BBPresetCustom ? section : section + 2;
}

- (NSArray<NSNumber *> *)choicesForSection:(NSInteger)section {
    return section == 1 ? @[@60, @90, @120, @180, @300, @600, @900] : @[@0, @64, @128, @256, @512];
}

- (NSString *)keyForSection:(NSInteger)section {
    return section == 1 ? BBTargetSecondsKey : BBMemoryCapMBKey;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    section = [self settingsSectionForDisplaySection:section];
    if (section == 0) return BBPresetCount;
    if (section == 4) return 2;
    return section == 1 || section == 2 ? [self choicesForSection:section].count : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"Playback buffer", @"Requested buffer ahead", @"Estimated media budget", @"Last policy this session", @"Playback diagnostics"][
        [self settingsSectionForDisplaySection:section]];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    NSInteger section = [self settingsSectionForDisplaySection:path.section];
    UITableViewCellStyle style = section == 0 ? UITableViewCellStyleSubtitle : UITableViewCellStyleDefault;
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:style reuseIdentifier:nil];
    NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
    if (section == 0) {
        cell.textLabel.text = @[@"Default", @"Low", @"Medium", @"Maximum", @"Custom"][path.row];
        if (path.row == BBPresetDefault) cell.detailTextLabel.text = @"Use YouTube’s own buffer policy";
        else if (path.row != BBPresetCustom) {
            BBBufferLimits limits = BBPresetLimits[path.row];
            cell.detailTextLabel.text = [NSString stringWithFormat:@"%ld seconds · %ld MiB",
                (long)limits.seconds, (long)limits.budgetMiB];
        }
        if (path.row == BBSelectedPreset()) cell.accessoryType = UITableViewCellAccessoryCheckmark;
    } else if (section == 4) {
        if (path.row == 0) {
            UISwitch *toggle = [UISwitch new];
            toggle.on = BBCollecting();
            toggle.accessibilityLabel = @"Collect playback log";
            [toggle addTarget:self action:@selector(toggleLog:) forControlEvents:UIControlEventValueChanged];
            cell.textLabel.text = toggle.accessibilityLabel;
            cell.accessoryView = toggle;
            cell.selectionStyle = UITableViewCellSelectionStyleNone;
        } else {
            cell.textLabel.text = @"Share playback log";
            cell.userInteractionEnabled = BBLogSnapshot().length > 0;
            cell.textLabel.enabled = cell.userInteractionEnabled;
        }
    } else if (section == 3) {
        cell.textLabel.text = BBPolicyStatus();
        cell.textLabel.numberOfLines = 0;
        cell.selectionStyle = UITableViewCellSelectionStyleNone;
    } else {
        NSNumber *value = [self choicesForSection:section][path.row];
        cell.textLabel.text = section == 1 ? [NSString stringWithFormat:@"%@ seconds", value] :
            (value.integerValue ? [NSString stringWithFormat:@"%@ MiB", value] : @"Automatic (100 MiB)");
        if (value.integerValue == [prefs integerForKey:[self keyForSection:section]])
            cell.accessoryType = UITableViewCellAccessoryCheckmark;
    }
    return cell;
}

- (void)toggleLog:(UISwitch *)sender {
    BBCollect(sender.on);
    [self.tableView reloadData];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    NSInteger section = [self settingsSectionForDisplaySection:path.section];
    if (section == 0) {
        [NSUserDefaults.standardUserDefaults setInteger:path.row forKey:BBPresetKey];
        [tableView reloadData];
        return;
    }
    if (section == 4 && path.row == 1) {
        NSString *log = BBLogSnapshot();
        if (!log.length) return;
        NSString *file = [NSString stringWithFormat:@"BufferBuddy-%@.txt", NSUUID.UUID.UUIDString];
        NSURL *url = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:file]];
        BOOL saved = [log writeToURL:url atomically:YES encoding:NSUTF8StringEncoding error:nil];
        UIActivityViewController *sheet = [[UIActivityViewController alloc]
            initWithActivityItems:saved ? @[url] : @[log] applicationActivities:nil];
        sheet.popoverPresentationController.sourceView = tableView;
        sheet.popoverPresentationController.sourceRect = [tableView rectForRowAtIndexPath:path];
        sheet.completionWithItemsHandler = ^(UIActivityType activity, BOOL done, NSArray *items, NSError *err) {
            if (saved) [NSFileManager.defaultManager removeItemAtURL:url error:nil];
        };
        [self presentViewController:sheet animated:YES completion:nil];
        return;
    }
    if (section != 1 && section != 2) return;
    [NSUserDefaults.standardUserDefaults setObject:[self choicesForSection:section][path.row]
                                           forKey:[self keyForSection:section]];
    [tableView reloadData];
}
@end

typedef void (*BBSetItems)(UIViewController *, SEL, NSMutableArray *, NSInteger, id, id, id, BOOL);
static BBSetItems originalSetItems;
static char BBRowMarker;

static void BBAddSettingsRow(UIViewController *controller, SEL cmd, NSMutableArray *items,
                             NSInteger category, id title, id icon, id description, BOOL hidden) {
    Class factory = NSClassFromString(@"YTSettingsSectionItem");
    if (category == 1 && items && [controller respondsToSelector:@selector(pushViewController:)] &&
        [factory respondsToSelector:@selector(itemWithTitle:titleDescription:accessibilityIdentifier:detailTextBlock:selectBlock:)]) {
        BOOL present = NO;
        for (id item in items) {
            if (objc_getAssociatedObject(item, &BBRowMarker)) { present = YES; break; }
        }
        if (!present) {
            __weak UIViewController *owner = controller;
            id row = [factory itemWithTitle:@"BufferBuddy" titleDescription:nil
                accessibilityIdentifier:@"BufferBuddy.Settings" detailTextBlock:nil
                selectBlock:^BOOL(id cell, NSUInteger index) {
                    if (!owner) return NO;
                    [owner pushViewController:[[BBSettingsController alloc] initWithStyle:UITableViewStyleInsetGrouped]];
                    return YES;
                }];
            if (row) {
                objc_setAssociatedObject(row, &BBRowMarker, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                items = [items mutableCopy];
                [items addObject:row];
            }
        }
    }
    originalSetItems(controller, cmd, items, category, title, icon, description, hidden);
}

void BBInstallSettings(void) {
    Class cls = NSClassFromString(@"YTSettingsViewController");
    SEL selector = @selector(setSectionItems:forCategory:title:icon:titleDescription:headerHidden:);
    Method method = class_getInstanceMethod(cls, selector);
    if (!method) return;
    NSMethodSignature *sig = [NSMethodSignature signatureWithObjCTypes:method_getTypeEncoding(method)];
    if (sig.numberOfArguments != 8 || strcmp(sig.methodReturnType, @encode(void))) return;
    const char *args[] = {"@", @encode(NSInteger), "@", "@", "@", @encode(BOOL)};
    for (NSUInteger i = 0; i < 6; ++i)
        if (strcmp([sig getArgumentTypeAtIndex:i + 2], args[i]) &&
            !(i == 1 && !strcmp([sig getArgumentTypeAtIndex:3], @encode(NSUInteger)))) return;
    originalSetItems = (BBSetItems)method_getImplementation(method);
    if (!class_addMethod(cls, selector, (IMP)BBAddSettingsRow, method_getTypeEncoding(method)))
        originalSetItems = (BBSetItems)method_setImplementation(method, (IMP)BBAddSettingsRow);
}
