#import <Foundation/Foundation.h>

typedef NS_ENUM(NSInteger, BBPlaybackBufferPreset) {
    BBPresetDefault,
    BBPresetLow,
    BBPresetMedium,
    BBPresetMaximum,
    BBPresetCustom,
    BBPresetCount,
};

typedef struct {
    NSInteger seconds;
    NSInteger budgetMiB;
} BBBufferLimits;

extern NSString *const BBPresetKey;
extern NSString *const BBTargetSecondsKey;
extern NSString *const BBMemoryCapMBKey;
extern const BBBufferLimits BBPresetLimits[BBPresetCount];
BBPlaybackBufferPreset BBSelectedPreset(void);
