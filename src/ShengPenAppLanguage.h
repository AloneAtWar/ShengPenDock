// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef SHENG_PEN_APP_LANGUAGE_H
#define SHENG_PEN_APP_LANGUAGE_H

#import <Foundation/Foundation.h>
#import "ShengPenLocalization.h"

static NSString *const kPrefLanguage = @"ShengPenLanguage";
static NSString *const kLanguageChanged = @"com.unixnu.sheng-pen-dock.languageChanged";

// Each executable is a single translation unit. Read and update only on the
// main thread. No defaults observation, bundle replacement or polling.
static ShengPenLanguage gLanguage;

static inline ShengPenLanguage SPResolveLanguage(id value, NSArray<NSString *> *preferred) {
    NSString *saved = [value isKindOfClass:[NSString class]] ? value : nil;
    // A corrupt NSString containing an embedded NUL must not match a prefix.
    if (![saved isEqualToString:@"en"] && ![saved isEqualToString:@"zh-Hans"]) saved = nil;

    const char **tags = calloc(preferred.count, sizeof(*tags));
    if (tags) {
        for (NSUInteger i = 0; i < preferred.count; ++i) {
            tags[i] = preferred[i].UTF8String;
        }
    }
    ShengPenLanguage result = sheng_pen_resolve_language(saved.UTF8String, tags, preferred.count);
    free(tags);
    return result;
}

static inline ShengPenLanguage SPReadLanguage(NSUserDefaults *defaults) {
    return SPResolveLanguage([defaults objectForKey:kPrefLanguage], NSLocale.preferredLanguages);
}

static inline NSString *SPSaveLanguage(NSUserDefaults *defaults, ShengPenLanguage language) {
    NSString *tag = [NSString stringWithUTF8String:sheng_pen_language_tag(language)];
    [defaults setObject:tag forKey:kPrefLanguage];
    return tag;
}

// Keep both literals visible to Clang so -Wformat checks every argument
// against both translations at each NSString formatting call.
#define SP_STRING(name, en, zh) \
    static NSString *const SP##name##EN = @en; \
    static NSString *const SP##name##ZH = @zh;
#include "ShengPenStrings.def"
#undef SP_STRING
#define SPText(key) (gLanguage == SPSimplifiedChinese ? key##ZH : key##EN)

#endif
