#import <Preferences/PSListController.h>

@interface BufferBuddyPrefsListController : PSListController
@end

@implementation BufferBuddyPrefsListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

@end
