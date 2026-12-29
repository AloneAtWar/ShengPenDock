// SPDX-License-Identifier: BSD-2-Clause-Patent
// macOS Foundation integration check. Never touch the app's real preferences.
#import "../src/ShengPenAppLanguage.h"
#include <assert.h>

int main(void) {
    @autoreleasepool {
        NSString *suite = [@"com.unixnu.sheng-pen-dock.tests." stringByAppendingString:NSUUID.UUID.UUIDString];
        NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        NSString *key = @"ShengPenProfileStoreV3";
        NSString *legacy = @"{\"version\":3,\"activeProfileId\":\"drawing\",\"profiles\":["
                            "{\"id\":\"drawing\",\"name\":\"绘图模式\",\"longPressMs\":520}]}";
        [defaults setObject:legacy forKey:key];
        NSArray<NSString *> *zh = @[@"ja-JP", @"zh-Hant-TW", @"en"];
        NSArray<NSString *> *en = @[@"en-GB", @"zh-CN"];
        assert(SPResolveLanguage([defaults objectForKey:kPrefLanguage], zh) == SPSimplifiedChinese);
        assert([defaults objectForKey:kPrefLanguage] == nil);

        SPSaveLanguage(defaults, SPEnglish);
        defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        assert([[defaults objectForKey:kPrefLanguage] isEqualToString:@"en"]);
        assert(SPResolveLanguage([defaults objectForKey:kPrefLanguage], zh) == SPEnglish);
        gLanguage = SPReadLanguage(defaults);
        assert([SPText(SPSettings) isEqualToString:@"Settings…"]);

        SPSaveLanguage(defaults, SPSimplifiedChinese);
        defaults = [[NSUserDefaults alloc] initWithSuiteName:suite];
        assert([[defaults objectForKey:kPrefLanguage] isEqualToString:@"zh-Hans"]);
        assert(SPResolveLanguage([defaults objectForKey:kPrefLanguage], en) == SPSimplifiedChinese);
        gLanguage = SPReadLanguage(defaults);
        assert([SPText(SPSettings) isEqualToString:@"偏好设置…"]);

        for (id bad in @[@42, @[@"en"], [NSString stringWithFormat:@"en%Cbad", (unichar)0], @"zh-Hant", @""]) {
            [defaults setObject:bad forKey:kPrefLanguage];
            assert(SPResolveLanguage([defaults objectForKey:kPrefLanguage], zh) == SPSimplifiedChinese);
            assert(SPResolveLanguage([defaults objectForKey:kPrefLanguage], en) == SPEnglish);
        }
        assert([[defaults stringForKey:key] isEqualToString:legacy]);
        [defaults removePersistentDomainForName:suite];
        puts("[PASS] language defaults and untouched v3 JSON");
    }
    return 0;
}
