// SPDX-License-Identifier: BSD-2-Clause-Patent
#ifndef SHENG_PEN_LOCALIZATION_H
#define SHENG_PEN_LOCALIZATION_H

#include "ShengPenSettingsCore.h"

typedef enum {
    SPEnglish,
    SPSimplifiedChinese
} ShengPenLanguage;

static inline const char *sheng_pen_language_tag(ShengPenLanguage language) {
    return language == SPSimplifiedChinese ? "zh-Hans" : "en";
}

// Only exact persisted tags count as explicit choices. Otherwise scan the
// primary subtags in preference order. Both Chinese scripts use zh-Hans.
static inline ShengPenLanguage sheng_pen_resolve_language(const char *saved,
                                                         const char *const *preferred,
                                                         size_t count) {
    if (saved && strcmp(saved, "en") == 0) return SPEnglish;
    if (saved && strcmp(saved, "zh-Hans") == 0) return SPSimplifiedChinese;
    for (size_t i = 0; preferred && i < count; ++i) {
        const char *tag = preferred[i];
        if (!tag || !tag[0] || !tag[1]) continue;
        if (tag[2] && tag[2] != '-' && tag[2] != '_') continue;
        if (sheng_pen_str_ieq_n(tag, 2, "zh")) return SPSimplifiedChinese;
        if (sheng_pen_str_ieq_n(tag, 2, "en")) return SPEnglish;
    }
    return SPEnglish;
}

typedef enum {
#define SP_STRING(key, en, zh) SP##key,
#include "ShengPenStrings.def"
#undef SP_STRING
    SPStringCount
} ShengPenString;

static inline const char *sheng_pen_text(ShengPenString key, ShengPenLanguage language) {
    static const char *const strings[][2] = {
#define SP_STRING(key, en, zh) {en, zh},
#include "ShengPenStrings.def"
#undef SP_STRING
    };
    if ((unsigned)key >= SPStringCount) return "";
    return strings[key][language == SPSimplifiedChinese];
}

// The v3 store retains its original names. Only translate factory names
// belonging to the matching built-in ID, never names of cloned profiles.
static inline const char *sheng_pen_display_name(const ShengPenProfile *p, ShengPenLanguage language) {
    if (!p) return "";
    if (!p->builtin) return p->name;
    ShengPenString key;
    const char *alias;
    if (strcmp(p->id, SHENG_PEN_PROFILE_ID_TABLET) == 0) {
        key = SPTablet;
        alias = "Tablet Mode";
    } else if (strcmp(p->id, SHENG_PEN_PROFILE_ID_DRAWING) == 0) {
        key = SPDrawing;
        alias = "Drawing Mode";
    } else {
        return p->name;
    }
    if (!p->name[0] || strcmp(p->name, alias) == 0 ||
        strcmp(p->name, sheng_pen_text(key, SPEnglish)) == 0 ||
        strcmp(p->name, sheng_pen_text(key, SPSimplifiedChinese)) == 0) {
        return sheng_pen_text(key, language);
    }
    return p->name;
}

#endif
