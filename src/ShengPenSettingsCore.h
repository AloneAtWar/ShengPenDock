// SPDX-License-Identifier: BSD-2-Clause-Patent
// Pure C11/C++20 Profile-centric configuration store, v2->v3 migration,
// unified 3-button independent Short/Long Press state machine (6 action slots),
// Focus Pen 80 ms HID key correlator, Focus key IMU air-mouse suppression
// classifier, AXRole/Bundle smart drag scroll bypass, continuous scroll &
// momentum phase state machine, sliding-window velocity estimator, post-scroll
// refractory filter, proximity-leave recovery, double-click tracker, continuous
// & impulse button smooth-scroll glide, Focus air-mouse visual cursor anchor
// freeze, and allowlisted kernel sysctl diff/batch builder for
// ShengPenDock.app v1.0.0 (Xiaomi Focus Pen 1st-Gen M80p on
// UniXNU-sheng macOS 27.3).
// Zero macOS framework dependencies; exhaustively host-tested under ASan/UBSan.
#ifndef SHENG_PEN_SETTINGS_CORE_H
#define SHENG_PEN_SETTINGS_CORE_H

#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

// Magic tag placed in kCGEventSourceUserData on all self-synthesized CGEvents
// ('SHPN') so our CGEventTap passes them straight through with zero recursion.
#define SHENG_PEN_EVENT_MAGIC               0x5348504Ell

// Focus Pen M80p HID Keyboard usages (Usage Page 0x07) & macOS virtual keycodes
#define SHENG_PEN_HID_KEY_LOWER             0x4Eu // PageDown
#define SHENG_PEN_HID_KEY_UPPER             0x4Bu // PageUp
#define SHENG_PEN_HID_KEY_FOCUS             0x6Eu // F19

#define SHENG_PEN_VK_LOWER                  121   // kVK_PageDown
#define SHENG_PEN_VK_UPPER                  116   // kVK_PageUp
#define SHENG_PEN_VK_FOCUS                  80    // kVK_F19

// Maximum correlation window (ms) between Focus Pen IOHIDManager / kernel r2
// report and the corresponding CGEventTap key event.
#define SHENG_PEN_KEY_CORRELATE_WINDOW_MS   80ull

// Maximum suppression window (ns) after a 0022:4D80 Mouse HID report when
// Focus Air-Mouse is disabled (default OFF).
#define SHENG_PEN_AIR_MOUSE_SUPPRESS_NS     80000000ull

// Profile store constants (v3.0.0)
#define SHENG_PEN_STORE_VERSION             3u
#define SHENG_PEN_MAX_PROFILES              12u
#define SHENG_PEN_PROFILE_ID_CAP            40u
#define SHENG_PEN_PROFILE_NAME_CAP          64u
#define SHENG_PEN_PROFILE_ID_TABLET         "tablet"
#define SHENG_PEN_PROFILE_ID_DRAWING        "drawing"

// Per-profile long-press threshold bounds (ms)
#define SHENG_PEN_LONG_PRESS_MIN_MS         300u
#define SHENG_PEN_LONG_PRESS_MAX_MS         800u
#define SHENG_PEN_LONG_PRESS_DEFAULT_MS     420u

// Scroll engine tuning bounds & inertia physics constants
#define SHENG_PEN_SENSITIVITY_MIN           0.5
#define SHENG_PEN_SENSITIVITY_MAX           3.0
#define SHENG_PEN_SENSITIVITY_DEFAULT       1.2

#define SHENG_PEN_DRAG_THRESHOLD_MIN        3.0
#define SHENG_PEN_DRAG_THRESHOLD_MAX        24.0
#define SHENG_PEN_DRAG_THRESHOLD_DEFAULT    10.0

#define SHENG_PEN_INERTIA_DECAY_RATE        5.5     // 1/s exponential friction
#define SHENG_PEN_INERTIA_MIN_START_VEL     260.0   // px/s minimum lift velocity to glide
#define SHENG_PEN_INERTIA_STOP_VEL          15.0    // px/s velocity cutoff
#define SHENG_PEN_INERTIA_MAX_VEL           2200.0  // px/s launch velocity cap
#define SHENG_PEN_STALE_MOVE_PAUSE_MS       120ull  // pause before lift suppresses fling
#define SHENG_PEN_SMOOTH_PAGE_IMPULSE_VEL   2000.0  // smooth half-page glide impulse

// Sliding-window velocity estimator & post-scroll refractory constants
#define SHENG_PEN_VEL_HISTORY_CAP           12u
#define SHENG_PEN_VEL_WINDOW_MS             36ull
#define SHENG_PEN_VEL_MIN_SPAN_MS           16ull
#define SHENG_PEN_REFRACTORY_WINDOW_MS      140ull
#define SHENG_PEN_REFRACTORY_MIN_THRESH_PX  16.0

// Synthetic click double-click tracker constants
#define SHENG_PEN_DBLCLICK_WINDOW_MS        450ull
#define SHENG_PEN_DBLCLICK_MAX_DIST_PX      6.0

// Button-triggered smooth scroll glide constants (SCROLL_DOWN / SCROLL_UP)
// Sign convention for macOS CGEventCreateScrollWheelEvent2(kCGScrollEventUnitPixel):
//   dy < 0 moves content up (viewport scrolls DOWN to reveal lower content)
//   dy > 0 moves content down (viewport scrolls UP to reveal higher content)
#define SHENG_PEN_BTN_GLIDE_TOTAL_PT        360.0
#define SHENG_PEN_BTN_GLIDE_DURATION_MS     144ull
#define SHENG_PEN_BTN_GLIDE_STEP_MS         8ull
#define SHENG_PEN_BTN_HOLD_INITIAL_STEP_PT  12
#define SHENG_PEN_BTN_HOLD_MIN_VEL_PTS      1100.0
#define SHENG_PEN_BTN_HOLD_MAX_VEL_PTS      2100.0
#define SHENG_PEN_BTN_HOLD_RAMP_MS          90.0
#define SHENG_PEN_BTN_HOLD_QUICK_TAP_MS     160ull
#define SHENG_PEN_BTN_HOLD_RELEASE_DECAY    7.5
#define SHENG_PEN_BTN_HOLD_MIN_COAST_DECAY  3.2
#define SHENG_PEN_BTN_HOLD_STOP_VEL_PTS     25.0

// Live kernel feel sysctl parameter bounds (kern.unixnu_pen_*)
// Aligned with UniXNU-sheng BootDiagExport.c (lift_drop 0..90, tap_slop 0..200)
#define SHENG_PEN_SYSCTL_HOVER_MOVE_MIN     0
#define SHENG_PEN_SYSCTL_HOVER_MOVE_MAX     1
#define SHENG_PEN_SYSCTL_LIFT_DROP_MIN      0
#define SHENG_PEN_SYSCTL_LIFT_DROP_MAX      90
#define SHENG_PEN_SYSCTL_LIFT_DROP_DEFAULT  55
#define SHENG_PEN_SYSCTL_TAP_SLOP_MIN       0
#define SHENG_PEN_SYSCTL_TAP_SLOP_MAX       200
#define SHENG_PEN_SYSCTL_TAP_SLOP_TABLET    90
#define SHENG_PEN_SYSCTL_TAP_SLOP_DRAWING   40
#define SHENG_PEN_SYSCTL_PMAX_MIN           1024
#define SHENG_PEN_SYSCTL_PMAX_MAX           16383
#define SHENG_PEN_SYSCTL_PMAX_SOFT          3000
#define SHENG_PEN_SYSCTL_PMAX_STD           4095
#define SHENG_PEN_SYSCTL_PMAX_FIRM          6000
#define SHENG_PEN_SYSCTL_PMAX_HIGH          8191

#define SHENG_PEN_SYSCTL_MASK_HOVER_MOVE    (1u << 0)
#define SHENG_PEN_SYSCTL_MASK_LIFT_DROP     (1u << 1)
#define SHENG_PEN_SYSCTL_MASK_TAP_SLOP      (1u << 2)
#define SHENG_PEN_SYSCTL_MASK_PMAX          (1u << 3)
#define SHENG_PEN_SYSCTL_MASK_ALL           0x0Fu

#define SHENG_PEN_BYPASS_BUNDLES_CAP        1024u

#define SHENG_PEN_DEFAULT_BYPASS_BUNDLES \
    "com.apple.freeform,com.apple.Preview,com.apple.Notes," \
    "com.adobe.Photoshop,com.adobe.illustrator,org.kde.krita," \
    "com.seriflabs.affinityphoto2,com.seriflabs.affinitydesigner2," \
    "com.figma.Desktop,org.blenderfoundation.blender,com.bohemiancoding.sketch3"

typedef enum {
    SHENG_PEN_KEY_NONE  = 0,
    SHENG_PEN_KEY_LOWER = 1,
    SHENG_PEN_KEY_UPPER = 2,
    SHENG_PEN_KEY_FOCUS = 3,
    SHENG_PEN_KEY_SLOTS = 4
} ShengPenKeySlot;

// Unified v3.0.0 selectable actions (available for every short/long slot)
typedef enum {
    SHENG_ACT_NONE                  = 0,  // 无
    SHENG_ACT_SWITCH_PROFILE_NEXT   = 1,  // 切换情景模式（循环）
    SHENG_ACT_SWITCH_PROFILE_TARGET = 2,  // 切换到指定情景模式
    SHENG_ACT_SCROLL_DOWN           = 3,  // 平滑向下滚动
    SHENG_ACT_SCROLL_UP             = 4,  // 平滑向上滚动
    SHENG_ACT_UNDO                  = 5,  // 撤销 Cmd+Z
    SHENG_ACT_REDO                  = 6,  // 重做 Shift+Cmd+Z
    SHENG_ACT_SCREENSHOT            = 7,  // 区域截屏 Shift+Cmd+4
    SHENG_ACT_SCREENSHOT_FULL       = 8,  // 全屏截屏 Shift+Cmd+3
    SHENG_ACT_PAGE_DOWN             = 9,  // 下一页 PageDown
    SHENG_ACT_PAGE_UP               = 10, // 上一页 PageUp
    SHENG_ACT_RIGHT_CLICK           = 11, // 鼠标右键
    SHENG_ACT_COPY                  = 12, // 复制 Cmd+C
    SHENG_ACT_PASTE                 = 13, // 粘贴 Cmd+V
    SHENG_ACT_SPACE                 = 14, // 空格 / 播放暂停
    SHENG_ACT_ESCAPE                = 15, // Esc 退出
    SHENG_ACT_HOLD_SCROLL           = 16, // 按住触发笔触滚动
    SHENG_ACT_COUNT                 = 17
} ShengPenAction;

// Legacy v2.2.0 action enum values preserved solely for one-time migration
typedef enum {
    SHENG_V2_BTN_NATIVE           = 0,
    SHENG_V2_BTN_RIGHT_CLICK      = 1,
    SHENG_V2_BTN_MIDDLE_CLICK     = 2,
    SHENG_V2_BTN_UNDO             = 3,
    SHENG_V2_BTN_REDO             = 4,
    SHENG_V2_BTN_SCREENSHOT       = 5,
    SHENG_V2_BTN_BROWSER_BACK     = 6,
    SHENG_V2_BTN_BROWSER_FORWARD  = 7,
    SHENG_V2_BTN_SMOOTH_PAGE_DOWN = 8,
    SHENG_V2_BTN_SMOOTH_PAGE_UP   = 9,
    SHENG_V2_BTN_HOLD_SCROLL      = 10,
    SHENG_V2_BTN_DISABLED         = 11,
    SHENG_V2_BTN_SCROLL_DOWN      = 12,
    SHENG_V2_BTN_SCROLL_UP        = 13,
    SHENG_V2_BTN_FOCUS_SMART      = 14
} ShengPenLegacyV2Action;

typedef enum {
    SHENG_SYSCTL_NONE       = 0,
    SHENG_SYSCTL_HOVER_MOVE = 1,
    SHENG_SYSCTL_LIFT_DROP  = 2,
    SHENG_SYSCTL_TAP_SLOP   = 3,
    SHENG_SYSCTL_PMAX       = 4
} ShengPenKernelSysctlId;

typedef enum {
    SHENG_PEN_SCROLL_OFF         = 0, // Native pressure/tilt passthrough
    SHENG_PEN_SCROLL_HOLD_BUTTON = 1, // Zero-false-positive hold-button scroll
    SHENG_PEN_SCROLL_TOUCH_DRAG  = 2  // Smart global stylus drag smooth scroll
} ShengPenScrollMode;

typedef enum {
    SHENG_DRAG_PASSTHROUGH  = 0,
    SHENG_DRAG_HOLD_SCROLL  = 1,
    SHENG_DRAG_SMART_SCROLL = 2
} ShengPenDragDecision;

typedef enum {
    SHENG_SCROLL_STATE_IDLE      = 0,
    SHENG_SCROLL_STATE_PENDING   = 1,
    SHENG_SCROLL_STATE_SCROLLING = 2,
    SHENG_SCROLL_STATE_INERTIA   = 3
} ShengPenScrollState;

// Exact macOS CGScrollPhase / CGMomentumScrollPhase integer values
typedef enum {
    SHENG_SCROLL_PHASE_NONE      = 0,
    SHENG_SCROLL_PHASE_BEGAN     = 1,
    SHENG_SCROLL_PHASE_CHANGED   = 2,
    SHENG_SCROLL_PHASE_ENDED     = 4,
    SHENG_SCROLL_PHASE_CANCELLED = 8
} ShengPenScrollPhase;

typedef enum {
    SHENG_MOMENTUM_NONE     = 0,
    SHENG_MOMENTUM_BEGIN    = 1,
    SHENG_MOMENTUM_CONTINUE = 2,
    SHENG_MOMENTUM_END      = 3
} ShengPenMomentumPhase;

typedef struct {
    ShengPenAction shortAction;
    char           shortTargetProfileId[SHENG_PEN_PROFILE_ID_CAP];
    ShengPenAction longAction;
    char           longTargetProfileId[SHENG_PEN_PROFILE_ID_CAP];
} ShengPenKeyBinding;

typedef struct {
    uint8_t syncEnabled;
    int32_t hoverMove;  // 0..1
    int32_t liftDrop;   // 0..90
    int32_t tapSlop;    // 0..200
    int32_t pmax;       // 1024..16383
} ShengPenKernelFeelConfig;

typedef struct {
    char                     id[SHENG_PEN_PROFILE_ID_CAP];
    char                     name[SHENG_PEN_PROFILE_NAME_CAP];
    uint8_t                  builtin;
    uint32_t                 longPressMs; // 300..800, default 420
    ShengPenKeyBinding       keys[SHENG_PEN_KEY_SLOTS];
    ShengPenScrollMode       scrollMode;
    uint8_t                  naturalScroll;
    uint8_t                  momentumEnabled;
    double                   scrollSpeed;
    double                   dragThresholdPx;
    char                     bypassBundles[SHENG_PEN_BYPASS_BUNDLES_CAP];
    ShengPenKernelFeelConfig kernelFeel;
} ShengPenProfile;

typedef struct {
    uint32_t        version;
    uint32_t        count;
    char            activeProfileId[SHENG_PEN_PROFILE_ID_CAP];
    uint8_t         enableFocusAirMouse; // default 0 (OFF -> suppress air-mouse drift)
    ShengPenProfile profiles[SHENG_PEN_MAX_PROFILES];
} ShengPenProfileStore;

typedef struct {
    int    scrollMode;
    int    naturalScroll;
    int    inertiaEnabled;
    double scrollSensitivity;
    double dragThresholdPx;
    int    lowerKeyAction;
    int    upperKeyAction;
    int    focusKeyAction;
    char   bypassBundles[SHENG_PEN_BYPASS_BUNDLES_CAP];
} ShengPenLegacyV2Config;

typedef struct {
    uint8_t  hidPressed[SHENG_PEN_KEY_SLOTS];
    uint8_t  hasHidDown[SHENG_PEN_KEY_SLOTS];
    uint64_t lastHidDownMs[SHENG_PEN_KEY_SLOTS];
    uint8_t  downClaimed[SHENG_PEN_KEY_SLOTS];
    uint8_t  hasHidUp[SHENG_PEN_KEY_SLOTS];
    uint64_t lastHidUpMs[SHENG_PEN_KEY_SLOTS];
    uint8_t  cgInterceptedActive[SHENG_PEN_KEY_SLOTS];
} ShengPenKeyCorrelator;

typedef enum {
    SHENG_KEY_CMD_NONE               = 0,
    SHENG_KEY_CMD_FIRE_DISCRETE      = 1,
    SHENG_KEY_CMD_START_GLIDE_HOLD   = 2,
    SHENG_KEY_CMD_STOP_GLIDE_HOLD    = 3,
    SHENG_KEY_CMD_FIRE_GLIDE_IMPULSE = 4,
    SHENG_KEY_CMD_START_HOLD_SCROLL  = 5,
    SHENG_KEY_CMD_STOP_HOLD_SCROLL   = 6
} ShengPenKeyCommandType;

typedef struct {
    uint8_t                startTimer;
    uint8_t                cancelTimer;
    uint64_t               timerGeneration;
    uint32_t               timerDelayMs;
    ShengPenKeyCommandType cmd;
    ShengPenAction         action;
    char                   targetProfileId[SHENG_PEN_PROFILE_ID_CAP];
} ShengPenKeyEngineOutput;

typedef struct {
    uint8_t        active;
    uint8_t        longFired;
    uint8_t        instantFired;
    uint8_t        continuousActive;
    uint64_t       downMs;
    uint64_t       generation;
    ShengPenAction activeContinuousAction;
} ShengPenKeySlotState;

typedef struct {
    ShengPenKeySlotState slots[SHENG_PEN_KEY_SLOTS];
} ShengPenKeyEngine;

typedef struct {
    uint64_t tsMs;
    double   dx;
    double   dy;
} ShengPenScrollSample;

typedef struct {
    ShengPenScrollState  state;
    uint8_t              holdHoverMode;
    uint8_t              scrollPhaseOpen;
    uint8_t              momentumPhaseOpen;
    double               downX;
    double               downY;
    double               lastX;
    double               lastY;
    double               activeDragThresholdPx;
    uint64_t             scrollStartMs;
    uint64_t             lastMoveMs;
    uint64_t             lastScrollEndMs;
    uint64_t             lastInertiaMs;
    double               velX;
    double               velY;
    double               accumX;
    double               accumY;
    ShengPenScrollSample velHist[SHENG_PEN_VEL_HISTORY_CAP];
    uint32_t             velHistHead;
    uint32_t             velHistCount;
} ShengPenScrollEngine;

typedef struct {
    uint8_t               consumeEvent;
    uint8_t               emitClick;
    double                clickX;
    double                clickY;
    uint8_t               emitScroll;
    int32_t               scrollDx;
    int32_t               scrollDy;
    ShengPenScrollPhase   scrollPhase;
    ShengPenMomentumPhase momentumPhase;
    uint8_t               startInertiaTimer;
    uint8_t               stopInertiaTimer;
} ShengPenScrollOutput;

typedef struct {
    uint64_t lastClickMs;
    double   lastClickX;
    double   lastClickY;
    int32_t  clickCount;
} ShengPenClickTracker;

typedef enum {
    SHENG_GLIDE_MODE_IMPULSE = 0,
    SHENG_GLIDE_MODE_HOLD    = 1
} ShengPenGlideMode;

typedef struct {
    uint8_t           active;
    uint8_t           phaseOpen;
    uint8_t           momentumPhaseOpen;
    uint8_t           held;
    ShengPenGlideMode mode;
    int               scrollDown;
    double            scrollSpeed;
    uint64_t          startMs;
    uint64_t          lastTickMs;
    uint64_t          durationMs;
    int32_t           targetDy;
    int32_t           emittedDy;
    double            accumDy;
    double            holdVel;
    double            coastDecay;
} ShengPenButtonGlide;

typedef struct {
    uint8_t               emitCancelPrev;
    ShengPenScrollPhase   prevClosePhase;
    ShengPenMomentumPhase prevCloseMomentumPhase;
    uint8_t               emitScroll;
    int32_t               scrollDy;
    ShengPenScrollPhase   scrollPhase;
    ShengPenMomentumPhase momentumPhase;
    uint8_t               startTimer;
    uint8_t               stopTimer;
} ShengPenButtonGlideOutput;

typedef struct {
    uint32_t count;
    char     assignments[4][64];
} ShengPenSysctlBatch;

typedef struct {
    uint64_t                 latestGen;
    uint8_t                  hasTarget;
    ShengPenKernelFeelConfig latestTarget;
} ShengPenSysctlCoalescer;

typedef struct {
    uint8_t hasLastNormal;
    double  lastNormalX;
    double  lastNormalY;
    uint8_t anchorLatched;
    double  anchorX;
    double  anchorY;
} ShengPenAirMouseAnchor;

typedef struct {
    uint8_t suppress;
    uint8_t warp;
    double  warpX;
    double  warpY;
} ShengPenAirMouseFilterOutput;

// ============================================================================
// Primitive Helpers (UTF-8 Boundary-Safe Copy & Clamping)
// ============================================================================

static inline size_t sheng_pen_utf8_lead_seq_len(unsigned char c) {
    if ((c & 0x80u) == 0x00u) return 1u;
    if ((c & 0xE0u) == 0xC0u) return 2u;
    if ((c & 0xF0u) == 0xE0u) return 3u;
    if ((c & 0xF8u) == 0xF0u) return 4u;
    return 0u;
}

// Trim raw_len back to a clean UTF-8 codepoint boundary so truncation never
// leaves a dangling lead byte or partial multi-byte UTF-8 sequence.
static inline size_t sheng_pen_utf8_trim_len(const char *src, size_t raw_len) {
    if (!src || raw_len == 0u) return 0u;
    size_t len = raw_len;
    size_t back = 0u;
    while (len > 0u && back < 4u && (((unsigned char)src[len - 1u]) & 0xC0u) == 0x80u) {
        --len;
        ++back;
    }
    if (len == 0u) return 0u;

    const size_t seq_start   = len - 1u;
    const size_t seq_present = back + 1u;
    const size_t expected    = sheng_pen_utf8_lead_seq_len((unsigned char)src[seq_start]);
    if (expected == 0u || seq_present < expected) {
        return seq_start;
    }
    if (seq_present > expected) {
        return seq_start + expected;
    }
    return raw_len;
}

static inline void sheng_pen_copy_str(char *dst, size_t dst_cap, const char *src) {
    if (!dst || dst_cap == 0u) return;
    if (!src) {
        dst[0] = '\0';
        return;
    }
    size_t len = strlen(src);
    if (len >= dst_cap) {
        len = sheng_pen_utf8_trim_len(src, dst_cap - 1u);
    } else {
        len = sheng_pen_utf8_trim_len(src, len);
    }
    if (len > 0u) {
        memcpy(dst, src, len);
    }
    dst[len] = '\0';
}

static inline double sheng_pen_clamp_d(double v, double lo, double hi) {
    if (v != v) return lo; // NaN guard
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline int32_t sheng_pen_clamp_i32(int32_t v, int32_t lo, int32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline uint32_t sheng_pen_clamp_u32(uint32_t v, uint32_t lo, uint32_t hi) {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

static inline ShengPenAction sheng_pen_sanitize_action(int raw) {
    if (raw < 0 || raw >= (int)SHENG_ACT_COUNT) return SHENG_ACT_NONE;
    return (ShengPenAction)raw;
}

static inline ShengPenScrollMode sheng_pen_sanitize_scroll_mode(int raw) {
    if (raw < (int)SHENG_PEN_SCROLL_OFF || raw > (int)SHENG_PEN_SCROLL_TOUCH_DRAG) {
        return SHENG_PEN_SCROLL_OFF;
    }
    return (ShengPenScrollMode)raw;
}

static inline int sheng_pen_action_is_scroll_glide(ShengPenAction act) {
    return (act == SHENG_ACT_SCROLL_DOWN || act == SHENG_ACT_SCROLL_UP) ? 1 : 0;
}

// Returns 1 ONLY for continuous hold-while-pressed actions (SCROLL_DOWN,
// SCROLL_UP, HOLD_SCROLL). All discrete actions return 0 so they distinguish
// short press (< longPressMs) vs long press (>= longPressMs) even when
// longAction == SHENG_ACT_NONE.
static inline int sheng_pen_action_is_continuous(uint8_t action) {
    return (action == (uint8_t)SHENG_ACT_SCROLL_DOWN ||
            action == (uint8_t)SHENG_ACT_SCROLL_UP ||
            action == (uint8_t)SHENG_ACT_HOLD_SCROLL) ? 1 : 0;
}

static inline int sheng_pen_key_binding_is_active(const ShengPenKeyBinding *b) {
    if (!b) return 0;
    return (b->shortAction != SHENG_ACT_NONE || b->longAction != SHENG_ACT_NONE) ? 1 : 0;
}

// ============================================================================
// Profile & Profile Store (v3.0.0 First-Class Model)
// ============================================================================

static inline void sheng_pen_kernel_feel_sanitize(ShengPenKernelFeelConfig *kf) {
    if (!kf) return;
    kf->syncEnabled = kf->syncEnabled ? 1u : 0u;
    kf->hoverMove   = sheng_pen_clamp_i32(kf->hoverMove, SHENG_PEN_SYSCTL_HOVER_MOVE_MIN, SHENG_PEN_SYSCTL_HOVER_MOVE_MAX);
    kf->liftDrop    = sheng_pen_clamp_i32(kf->liftDrop,  SHENG_PEN_SYSCTL_LIFT_DROP_MIN,  SHENG_PEN_SYSCTL_LIFT_DROP_MAX);
    kf->tapSlop     = sheng_pen_clamp_i32(kf->tapSlop,   SHENG_PEN_SYSCTL_TAP_SLOP_MIN,   SHENG_PEN_SYSCTL_TAP_SLOP_MAX);
    kf->pmax        = sheng_pen_clamp_i32(kf->pmax,      SHENG_PEN_SYSCTL_PMAX_MIN,       SHENG_PEN_SYSCTL_PMAX_MAX);
}

static inline void sheng_pen_profile_sanitize(ShengPenProfile *p) {
    if (!p) return;
    p->id[SHENG_PEN_PROFILE_ID_CAP - 1u] = '\0';
    p->name[SHENG_PEN_PROFILE_NAME_CAP - 1u] = '\0';
    p->builtin = p->builtin ? 1u : 0u;
    p->longPressMs = sheng_pen_clamp_u32(
        p->longPressMs, SHENG_PEN_LONG_PRESS_MIN_MS, SHENG_PEN_LONG_PRESS_MAX_MS);
    for (int s = 0; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        p->keys[s].shortAction = sheng_pen_sanitize_action((int)p->keys[s].shortAction);
        p->keys[s].longAction  = sheng_pen_sanitize_action((int)p->keys[s].longAction);
        p->keys[s].shortTargetProfileId[SHENG_PEN_PROFILE_ID_CAP - 1u] = '\0';
        p->keys[s].longTargetProfileId[SHENG_PEN_PROFILE_ID_CAP - 1u] = '\0';
    }
    p->scrollMode = sheng_pen_sanitize_scroll_mode((int)p->scrollMode);
    p->naturalScroll = p->naturalScroll ? 1u : 0u;
    p->momentumEnabled = p->momentumEnabled ? 1u : 0u;
    p->scrollSpeed = sheng_pen_clamp_d(
        p->scrollSpeed, SHENG_PEN_SENSITIVITY_MIN, SHENG_PEN_SENSITIVITY_MAX);
    p->dragThresholdPx = sheng_pen_clamp_d(
        p->dragThresholdPx, SHENG_PEN_DRAG_THRESHOLD_MIN, SHENG_PEN_DRAG_THRESHOLD_MAX);
    p->bypassBundles[SHENG_PEN_BYPASS_BUNDLES_CAP - 1u] = '\0';
    sheng_pen_kernel_feel_sanitize(&p->kernelFeel);
}

static inline void sheng_pen_profile_init_tablet(ShengPenProfile *p) {
    if (!p) return;
    memset(p, 0, sizeof(*p));
    sheng_pen_copy_str(p->id, sizeof(p->id), SHENG_PEN_PROFILE_ID_TABLET);
    sheng_pen_copy_str(p->name, sizeof(p->name), "\xE5\xB9\xB3\xE6\x9D\xBF\xE6\xA8\xA1\xE5\xBC\x8F"); // 平板模式
    p->builtin = 1u;
    p->longPressMs = SHENG_PEN_LONG_PRESS_DEFAULT_MS;

    p->keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_SCROLL_DOWN;
    p->keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_NONE;
    p->keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_SCROLL_UP;
    p->keys[SHENG_PEN_KEY_UPPER].longAction  = SHENG_ACT_NONE;
    p->keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_SWITCH_PROFILE_NEXT;
    p->keys[SHENG_PEN_KEY_FOCUS].longAction  = SHENG_ACT_SCREENSHOT;

    p->scrollMode = SHENG_PEN_SCROLL_TOUCH_DRAG;
    p->naturalScroll = 1u;
    p->momentumEnabled = 1u;
    p->scrollSpeed = SHENG_PEN_SENSITIVITY_DEFAULT;
    p->dragThresholdPx = SHENG_PEN_DRAG_THRESHOLD_DEFAULT;
    sheng_pen_copy_str(p->bypassBundles, sizeof(p->bypassBundles), SHENG_PEN_DEFAULT_BYPASS_BUNDLES);

    p->kernelFeel.syncEnabled = 1u;
    p->kernelFeel.hoverMove   = 0;
    p->kernelFeel.liftDrop    = SHENG_PEN_SYSCTL_LIFT_DROP_DEFAULT;
    p->kernelFeel.tapSlop     = SHENG_PEN_SYSCTL_TAP_SLOP_TABLET;
    p->kernelFeel.pmax        = SHENG_PEN_SYSCTL_PMAX_STD;
    sheng_pen_profile_sanitize(p);
}

static inline void sheng_pen_profile_init_drawing(ShengPenProfile *p) {
    if (!p) return;
    memset(p, 0, sizeof(*p));
    sheng_pen_copy_str(p->id, sizeof(p->id), SHENG_PEN_PROFILE_ID_DRAWING);
    sheng_pen_copy_str(p->name, sizeof(p->name), "\xE7\xBB\x98\xE5\x9B\xBE\xE6\xA8\xA1\xE5\xBC\x8F"); // 绘图模式
    p->builtin = 1u;
    p->longPressMs = SHENG_PEN_LONG_PRESS_DEFAULT_MS;

    p->keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_UNDO;
    p->keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_NONE;
    p->keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_REDO;
    p->keys[SHENG_PEN_KEY_UPPER].longAction  = SHENG_ACT_NONE;
    p->keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_SWITCH_PROFILE_NEXT;
    p->keys[SHENG_PEN_KEY_FOCUS].longAction  = SHENG_ACT_SCREENSHOT;

    p->scrollMode = SHENG_PEN_SCROLL_OFF;
    p->naturalScroll = 1u;
    p->momentumEnabled = 1u;
    p->scrollSpeed = SHENG_PEN_SENSITIVITY_DEFAULT;
    p->dragThresholdPx = SHENG_PEN_DRAG_THRESHOLD_DEFAULT;
    sheng_pen_copy_str(p->bypassBundles, sizeof(p->bypassBundles), SHENG_PEN_DEFAULT_BYPASS_BUNDLES);

    p->kernelFeel.syncEnabled = 1u;
    p->kernelFeel.hoverMove   = 1;
    p->kernelFeel.liftDrop    = SHENG_PEN_SYSCTL_LIFT_DROP_DEFAULT;
    p->kernelFeel.tapSlop     = SHENG_PEN_SYSCTL_TAP_SLOP_DRAWING;
    p->kernelFeel.pmax        = SHENG_PEN_SYSCTL_PMAX_STD;
    sheng_pen_profile_sanitize(p);
}

static inline int sheng_pen_profile_has_hold_scroll_button(const ShengPenProfile *p) {
    if (!p) return 0;
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        if (p->keys[s].shortAction == SHENG_ACT_HOLD_SCROLL ||
            p->keys[s].longAction  == SHENG_ACT_HOLD_SCROLL) {
            return 1;
        }
    }
    return 0;
}

static inline int sheng_pen_profile_needs_event_tap(const ShengPenProfile *p) {
    if (!p) return 0;
    if (p->scrollMode != SHENG_PEN_SCROLL_OFF) return 1;
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        if (sheng_pen_key_binding_is_active(&p->keys[s])) return 1;
    }
    return 0;
}

static inline int sheng_pen_store_find_index(const ShengPenProfileStore *store, const char *id) {
    if (!store || !id || !id[0]) return -1;
    const uint32_t n = (store->count <= SHENG_PEN_MAX_PROFILES) ? store->count : SHENG_PEN_MAX_PROFILES;
    for (uint32_t i = 0u; i < n; ++i) {
        if (strcmp(store->profiles[i].id, id) == 0) return (int)i;
    }
    return -1;
}

static inline void sheng_pen_store_sanitize(ShengPenProfileStore *store) {
    if (!store) return;
    store->version = SHENG_PEN_STORE_VERSION;
    store->enableFocusAirMouse = store->enableFocusAirMouse ? 1u : 0u;
    store->activeProfileId[SHENG_PEN_PROFILE_ID_CAP - 1u] = '\0';

    if (store->count > SHENG_PEN_MAX_PROFILES) {
        store->count = SHENG_PEN_MAX_PROFILES;
    }

    // Deduplicate & sanitize existing entries
    uint32_t write_idx = 0u;
    for (uint32_t i = 0u; i < store->count; ++i) {
        ShengPenProfile tmp = store->profiles[i];
        sheng_pen_profile_sanitize(&tmp);
        if (!tmp.id[0]) continue;
        int dup = 0;
        for (uint32_t j = 0u; j < write_idx; ++j) {
            if (strcmp(store->profiles[j].id, tmp.id) == 0) {
                dup = 1;
                break;
            }
        }
        if (dup) continue;
        if (strcmp(tmp.id, SHENG_PEN_PROFILE_ID_TABLET) == 0 ||
            strcmp(tmp.id, SHENG_PEN_PROFILE_ID_DRAWING) == 0) {
            tmp.builtin = 1u;
        } else {
            tmp.builtin = 0u;
        }
        if (!tmp.name[0]) {
            sheng_pen_copy_str(tmp.name, sizeof(tmp.name), tmp.id);
        }
        store->profiles[write_idx++] = tmp;
    }
    store->count = write_idx;

    // Ensure built-in tablet profile always exists
    if (sheng_pen_store_find_index(store, SHENG_PEN_PROFILE_ID_TABLET) < 0) {
        if (store->count >= SHENG_PEN_MAX_PROFILES) {
            store->count = SHENG_PEN_MAX_PROFILES - 1u;
        }
        for (uint32_t i = store->count; i > 0u; --i) {
            store->profiles[i] = store->profiles[i - 1u];
        }
        sheng_pen_profile_init_tablet(&store->profiles[0]);
        store->count++;
    }

    // Ensure built-in drawing profile always exists
    if (sheng_pen_store_find_index(store, SHENG_PEN_PROFILE_ID_DRAWING) < 0) {
        if (store->count >= SHENG_PEN_MAX_PROFILES) {
            store->count = SHENG_PEN_MAX_PROFILES - 1u;
        }
        uint32_t insert_at = (store->count >= 1u) ? 1u : 0u;
        for (uint32_t i = store->count; i > insert_at; --i) {
            store->profiles[i] = store->profiles[i - 1u];
        }
        sheng_pen_profile_init_drawing(&store->profiles[insert_at]);
        store->count++;
    }

    // Ensure activeProfileId points to an existing profile (fallback to tablet)
    if (sheng_pen_store_find_index(store, store->activeProfileId) < 0) {
        sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), SHENG_PEN_PROFILE_ID_TABLET);
    }

    // Sanitize targetProfileId references on SWITCH_PROFILE_TARGET slots
    for (uint32_t i = 0u; i < store->count; ++i) {
        for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
            ShengPenKeyBinding *b = &store->profiles[i].keys[s];
            if (b->shortTargetProfileId[0] &&
                sheng_pen_store_find_index(store, b->shortTargetProfileId) < 0) {
                b->shortTargetProfileId[0] = '\0';
            }
            if (b->longTargetProfileId[0] &&
                sheng_pen_store_find_index(store, b->longTargetProfileId) < 0) {
                b->longTargetProfileId[0] = '\0';
            }
        }
    }
}

static inline void sheng_pen_store_init_default(ShengPenProfileStore *store) {
    if (!store) return;
    memset(store, 0, sizeof(*store));
    store->version = SHENG_PEN_STORE_VERSION;
    store->count = 2u;
    store->enableFocusAirMouse = 0u;
    sheng_pen_profile_init_tablet(&store->profiles[0]);
    sheng_pen_profile_init_drawing(&store->profiles[1]);
    sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), SHENG_PEN_PROFILE_ID_TABLET);
}

static inline int sheng_pen_store_active_index(const ShengPenProfileStore *store) {
    if (!store || store->count == 0u) return -1;
    int idx = sheng_pen_store_find_index(store, store->activeProfileId);
    if (idx >= 0) return idx;
    idx = sheng_pen_store_find_index(store, SHENG_PEN_PROFILE_ID_TABLET);
    return (idx >= 0) ? idx : 0;
}

static inline const ShengPenProfile *sheng_pen_store_active_profile(const ShengPenProfileStore *store) {
    int idx = sheng_pen_store_active_index(store);
    if (idx < 0) return NULL;
    return &store->profiles[idx];
}

static inline ShengPenProfile *sheng_pen_store_active_profile_mut(ShengPenProfileStore *store) {
    int idx = sheng_pen_store_active_index(store);
    if (idx < 0) return NULL;
    return &store->profiles[idx];
}

static inline int sheng_pen_store_set_active(ShengPenProfileStore *store, const char *id) {
    if (!store || !id || !id[0]) return 0;
    int idx = sheng_pen_store_find_index(store, id);
    if (idx < 0) return 0;
    sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), store->profiles[idx].id);
    return 1;
}

static inline const ShengPenProfile *sheng_pen_store_cycle_next(ShengPenProfileStore *store) {
    if (!store || store->count == 0u) return NULL;
    int cur = sheng_pen_store_active_index(store);
    uint32_t next_idx = (cur >= 0) ? (((uint32_t)cur + 1u) % store->count) : 0u;
    sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), store->profiles[next_idx].id);
    return &store->profiles[next_idx];
}

static inline int sheng_pen_store_needs_event_tap(const ShengPenProfileStore *store) {
    if (!store) return 0;
    // When Focus air-mouse suppression is enabled (enableFocusAirMouse == 0, default),
    // the passive CGEventTap must stay active to filter IMU drift MouseMoved events.
    if (!store->enableFocusAirMouse) return 1;
    const ShengPenProfile *active = sheng_pen_store_active_profile(store);
    return sheng_pen_profile_needs_event_tap(active);
}

static inline int sheng_pen_store_name_exists(const ShengPenProfileStore *store, const char *name) {
    if (!store || !name) return 0;
    for (uint32_t i = 0u; i < store->count; ++i) {
        if (strcmp(store->profiles[i].name, name) == 0) return 1;
    }
    return 0;
}

static inline int sheng_pen_store_add_custom(ShengPenProfileStore *store,
                                             const char *clone_from_id,
                                             const char *optional_name,
                                             char *out_id,
                                             size_t out_id_cap) {
    if (!store || store->count >= SHENG_PEN_MAX_PROFILES) return -1;

    int src_idx = sheng_pen_store_find_index(store, clone_from_id);
    if (src_idx < 0) src_idx = sheng_pen_store_active_index(store);

    ShengPenProfile p;
    if (src_idx >= 0) {
        p = store->profiles[src_idx];
    } else {
        sheng_pen_profile_init_tablet(&p);
    }
    p.builtin = 0u;

    // Pick lowest unused custom_<N> ID
    char id_buf[SHENG_PEN_PROFILE_ID_CAP];
    id_buf[0] = '\0';
    for (uint32_t n = 1u; n <= 999u; ++n) {
        snprintf(id_buf, sizeof(id_buf), "custom_%u", n);
        if (sheng_pen_store_find_index(store, id_buf) < 0) break;
    }
    sheng_pen_copy_str(p.id, sizeof(p.id), id_buf);

    if (optional_name && optional_name[0]) {
        sheng_pen_copy_str(p.name, sizeof(p.name), optional_name);
    } else {
        char name_buf[SHENG_PEN_PROFILE_NAME_CAP];
        name_buf[0] = '\0';
        for (uint32_t n = 1u; n <= 999u; ++n) {
            // "自定义情景 %u"
            snprintf(name_buf, sizeof(name_buf), "\xE8\x87\xAA\xE5\xAE\x9A\xE4\xB9\x89\xE6\x83\x85\xE6\x99\xAF %u", n);
            if (!sheng_pen_store_name_exists(store, name_buf)) break;
        }
        sheng_pen_copy_str(p.name, sizeof(p.name), name_buf);
    }

    sheng_pen_profile_sanitize(&p);
    uint32_t new_idx = store->count;
    store->profiles[new_idx] = p;
    store->count++;

    if (out_id && out_id_cap > 0u) {
        sheng_pen_copy_str(out_id, out_id_cap, p.id);
    }
    return (int)new_idx;
}

static inline int sheng_pen_store_rename(ShengPenProfileStore *store,
                                         const char *id,
                                         const char *new_name) {
    if (!store || !id || !new_name) return 0;
    int idx = sheng_pen_store_find_index(store, id);
    if (idx < 0 || store->profiles[idx].builtin) return 0;

    // Trim leading/trailing ASCII whitespace
    const char *start = new_name;
    while (*start == ' ' || *start == '\t' || *start == '\r' || *start == '\n') ++start;
    const char *end = start + strlen(start);
    while (end > start && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '\r' || end[-1] == '\n')) --end;
    if (end <= start) return 0;

    size_t len = (size_t)(end - start);
    if (len >= SHENG_PEN_PROFILE_NAME_CAP) {
        len = SHENG_PEN_PROFILE_NAME_CAP - 1u;
    }
    len = sheng_pen_utf8_trim_len(start, len);
    // Re-trim any trailing ASCII whitespace exposed after UTF-8 boundary trim
    while (len > 0u && (start[len - 1u] == ' ' || start[len - 1u] == '\t' ||
                        start[len - 1u] == '\r' || start[len - 1u] == '\n')) {
        --len;
    }
    if (len == 0u) return 0;
    memcpy(store->profiles[idx].name, start, len);
    store->profiles[idx].name[len] = '\0';
    return 1;
}

static inline int sheng_pen_store_delete(ShengPenProfileStore *store, const char *id) {
    if (!store || !id || !id[0]) return 0;
    int idx = sheng_pen_store_find_index(store, id);
    if (idx < 0 || store->profiles[idx].builtin) return 0;

    const int was_active = (strcmp(store->activeProfileId, id) == 0) ? 1 : 0;
    for (uint32_t i = (uint32_t)idx; i + 1u < store->count; ++i) {
        store->profiles[i] = store->profiles[i + 1u];
    }
    store->count--;
    memset(&store->profiles[store->count], 0, sizeof(store->profiles[store->count]));

    if (was_active) {
        sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), SHENG_PEN_PROFILE_ID_TABLET);
    }

    // Clear any SWITCH_PROFILE_TARGET references pointing to the deleted profile
    for (uint32_t i = 0u; i < store->count; ++i) {
        for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
            ShengPenKeyBinding *b = &store->profiles[i].keys[s];
            if (strcmp(b->shortTargetProfileId, id) == 0) b->shortTargetProfileId[0] = '\0';
            if (strcmp(b->longTargetProfileId, id) == 0)  b->longTargetProfileId[0] = '\0';
        }
    }
    return 1;
}

static inline int sheng_pen_store_reset_builtin(ShengPenProfileStore *store, const char *id) {
    if (!store || !id) return 0;
    int idx = sheng_pen_store_find_index(store, id);
    if (idx < 0 || !store->profiles[idx].builtin) return 0;
    if (strcmp(id, SHENG_PEN_PROFILE_ID_TABLET) == 0) {
        sheng_pen_profile_init_tablet(&store->profiles[idx]);
        return 1;
    }
    if (strcmp(id, SHENG_PEN_PROFILE_ID_DRAWING) == 0) {
        sheng_pen_profile_init_drawing(&store->profiles[idx]);
        return 1;
    }
    return 0;
}

// ============================================================================
// Seamless One-Time Migration from v2.2.0 Legacy UserDefaults
// ============================================================================

static inline void sheng_pen_legacy_v2_action_to_binding(int v2_action, ShengPenKeyBinding *out) {
    if (!out) return;
    memset(out, 0, sizeof(*out));
    switch (v2_action) {
        case SHENG_V2_BTN_RIGHT_CLICK:
            out->shortAction = SHENG_ACT_RIGHT_CLICK;
            break;
        case SHENG_V2_BTN_UNDO:
            out->shortAction = SHENG_ACT_UNDO;
            break;
        case SHENG_V2_BTN_REDO:
            out->shortAction = SHENG_ACT_REDO;
            break;
        case SHENG_V2_BTN_SCREENSHOT:
            out->shortAction = SHENG_ACT_SCREENSHOT;
            break;
        case SHENG_V2_BTN_SMOOTH_PAGE_DOWN:
        case SHENG_V2_BTN_SCROLL_DOWN:
            out->shortAction = SHENG_ACT_SCROLL_DOWN;
            break;
        case SHENG_V2_BTN_SMOOTH_PAGE_UP:
        case SHENG_V2_BTN_SCROLL_UP:
            out->shortAction = SHENG_ACT_SCROLL_UP;
            break;
        case SHENG_V2_BTN_HOLD_SCROLL:
            out->shortAction = SHENG_ACT_HOLD_SCROLL;
            break;
        case SHENG_V2_BTN_FOCUS_SMART:
            out->shortAction = SHENG_ACT_SWITCH_PROFILE_NEXT;
            out->longAction  = SHENG_ACT_SCREENSHOT;
            break;
        case SHENG_V2_BTN_NATIVE:
        case SHENG_V2_BTN_MIDDLE_CLICK:
        case SHENG_V2_BTN_BROWSER_BACK:
        case SHENG_V2_BTN_BROWSER_FORWARD:
        case SHENG_V2_BTN_DISABLED:
        default:
            out->shortAction = SHENG_ACT_NONE;
            out->longAction  = SHENG_ACT_NONE;
            break;
    }
}

static inline void sheng_pen_store_migrate_from_v2(ShengPenProfileStore *store,
                                                   const ShengPenLegacyV2Config *v2) {
    if (!store) return;
    sheng_pen_store_init_default(store);
    if (!v2) return;

    const ShengPenScrollMode mode = sheng_pen_sanitize_scroll_mode(v2->scrollMode);
    const int is_v2_drawing = (mode == SHENG_PEN_SCROLL_OFF &&
                               v2->lowerKeyAction == SHENG_V2_BTN_UNDO) ? 1 : 0;
    const int is_v2_tablet  = (mode == SHENG_PEN_SCROLL_TOUCH_DRAG ||
                               (v2->lowerKeyAction == SHENG_V2_BTN_SCROLL_DOWN &&
                                v2->upperKeyAction == SHENG_V2_BTN_SCROLL_UP)) ? 1 : 0;
    const int is_v2_untouched_default = (mode == SHENG_PEN_SCROLL_OFF &&
                                         v2->lowerKeyAction == SHENG_V2_BTN_NATIVE &&
                                         v2->upperKeyAction == SHENG_V2_BTN_NATIVE &&
                                         v2->focusKeyAction == SHENG_V2_BTN_NATIVE) ? 1 : 0;

    if (is_v2_untouched_default) {
        // Fresh/default v2 user: upgrade smoothly into v3 tablet profile, preserving custom bypass list
        if (v2->bypassBundles[0]) {
            sheng_pen_copy_str(store->profiles[0].bypassBundles,
                               sizeof(store->profiles[0].bypassBundles), v2->bypassBundles);
            sheng_pen_copy_str(store->profiles[1].bypassBundles,
                               sizeof(store->profiles[1].bypassBundles), v2->bypassBundles);
        }
        sheng_pen_store_sanitize(store);
        return;
    }

    ShengPenProfile *target = NULL;
    if (is_v2_drawing) {
        target = &store->profiles[1]; // built-in drawing
        sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), SHENG_PEN_PROFILE_ID_DRAWING);
    } else if (is_v2_tablet) {
        target = &store->profiles[0]; // built-in tablet
        sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), SHENG_PEN_PROFILE_ID_TABLET);
    } else {
        // User had a bespoke v2 configuration -> preserve into a custom profile
        char new_id[SHENG_PEN_PROFILE_ID_CAP];
        int idx = sheng_pen_store_add_custom(
            store, SHENG_PEN_PROFILE_ID_TABLET,
            "\xE5\xB7\xB2\xE8\xBF\x81\xE7\xA7\xBB\xE9\x85\x8D\xE7\xBD\xAE", // 已迁移配置
            new_id, sizeof(new_id));
        if (idx >= 0) {
            target = &store->profiles[idx];
            sheng_pen_copy_str(store->activeProfileId, sizeof(store->activeProfileId), new_id);
        } else {
            target = &store->profiles[0];
        }
    }

    target->scrollMode      = mode;
    target->naturalScroll   = v2->naturalScroll ? 1u : 0u;
    target->momentumEnabled = v2->inertiaEnabled ? 1u : 0u;
    target->scrollSpeed     = sheng_pen_clamp_d(v2->scrollSensitivity, SHENG_PEN_SENSITIVITY_MIN, SHENG_PEN_SENSITIVITY_MAX);
    target->dragThresholdPx = sheng_pen_clamp_d(v2->dragThresholdPx, SHENG_PEN_DRAG_THRESHOLD_MIN, SHENG_PEN_DRAG_THRESHOLD_MAX);
    if (v2->bypassBundles[0]) {
        sheng_pen_copy_str(target->bypassBundles, sizeof(target->bypassBundles), v2->bypassBundles);
    }
    sheng_pen_legacy_v2_action_to_binding(v2->lowerKeyAction, &target->keys[SHENG_PEN_KEY_LOWER]);
    sheng_pen_legacy_v2_action_to_binding(v2->upperKeyAction, &target->keys[SHENG_PEN_KEY_UPPER]);
    sheng_pen_legacy_v2_action_to_binding(v2->focusKeyAction, &target->keys[SHENG_PEN_KEY_FOCUS]);
    sheng_pen_store_sanitize(store);
}

// ============================================================================
// Focus Pen Key Mapping & Correlation (Zero False Positives on Main Keyboard)
// ============================================================================

static inline ShengPenKeySlot sheng_pen_key_slot_from_hid_usage(uint32_t usage) {
    if (usage == SHENG_PEN_HID_KEY_LOWER) return SHENG_PEN_KEY_LOWER;
    if (usage == SHENG_PEN_HID_KEY_UPPER) return SHENG_PEN_KEY_UPPER;
    if (usage == SHENG_PEN_HID_KEY_FOCUS) return SHENG_PEN_KEY_FOCUS;
    return SHENG_PEN_KEY_NONE;
}

static inline ShengPenKeySlot sheng_pen_key_slot_from_vk(int64_t vk) {
    if (vk == SHENG_PEN_VK_LOWER) return SHENG_PEN_KEY_LOWER;
    if (vk == SHENG_PEN_VK_UPPER) return SHENG_PEN_KEY_UPPER;
    if (vk == SHENG_PEN_VK_FOCUS) return SHENG_PEN_KEY_FOCUS;
    return SHENG_PEN_KEY_NONE;
}

static inline uint32_t sheng_pen_hid_usage_for_slot(ShengPenKeySlot slot) {
    if (slot == SHENG_PEN_KEY_LOWER) return SHENG_PEN_HID_KEY_LOWER;
    if (slot == SHENG_PEN_KEY_UPPER) return SHENG_PEN_HID_KEY_UPPER;
    if (slot == SHENG_PEN_KEY_FOCUS) return SHENG_PEN_HID_KEY_FOCUS;
    return 0u;
}

static inline void sheng_pen_key_correlator_init(ShengPenKeyCorrelator *corr) {
    if (!corr) return;
    memset(corr, 0, sizeof(*corr));
}

static inline void sheng_pen_key_correlator_record_hid(ShengPenKeyCorrelator *corr,
                                                       ShengPenKeySlot slot,
                                                       int pressed,
                                                       uint64_t now_ms) {
    if (!corr || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) return;
    if (pressed) {
        corr->hidPressed[slot] = 1u;
        corr->hasHidDown[slot] = 1u;
        corr->lastHidDownMs[slot] = now_ms;
        corr->downClaimed[slot] = 0u;
    } else {
        corr->hidPressed[slot] = 0u;
        corr->hasHidUp[slot] = 1u;
        corr->lastHidUpMs[slot] = now_ms;
    }
}

// Determine whether a CGEventTap KeyDown/KeyUp originated from the Focus Pen
// (matched within SHENG_PEN_KEY_CORRELATE_WINDOW_MS of a 0022:4D80/4D81 HID
// report, or paired with an already-intercepted Focus Pen KeyDown).
// Non-pen keyboards (such as Xiaomi Magnetic Keyboard Cover PageUp/PageDown)
// will not have a recent Focus Pen HID timestamp and therefore return 0.
static inline int sheng_pen_key_correlator_match_cg_event(ShengPenKeyCorrelator *corr,
                                                          ShengPenKeySlot slot,
                                                          int is_key_down,
                                                          int is_auto_repeat,
                                                          uint64_t now_ms) {
    if (!corr || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) return 0;

    if (is_key_down) {
        if (is_auto_repeat) {
            return corr->cgInterceptedActive[slot] ? 1 : 0;
        }
        if (corr->hasHidDown[slot] &&
            !corr->downClaimed[slot] &&
            now_ms >= corr->lastHidDownMs[slot] &&
            (now_ms - corr->lastHidDownMs[slot]) <= SHENG_PEN_KEY_CORRELATE_WINDOW_MS) {
            corr->downClaimed[slot] = 1u;
            corr->cgInterceptedActive[slot] = 1u;
            return 1;
        }
        return 0;
    }

    // KeyUp: ONLY match if we intercepted the paired KeyDown. Never consume an
    // unpaired KeyUp whose KeyDown was passed through (prevents stuck key repeat).
    if (corr->cgInterceptedActive[slot]) {
        corr->cgInterceptedActive[slot] = 0u;
        corr->hidPressed[slot] = 0u;
        corr->hasHidDown[slot] = 0u;
        corr->hasHidUp[slot] = 0u;
        return 1;
    }
    corr->hasHidUp[slot] = 0u;
    return 0;
}

static inline int sheng_pen_key_correlator_is_slot_intercepted(const ShengPenKeyCorrelator *corr,
                                                               ShengPenKeySlot slot) {
    if (!corr || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) return 0;
    return corr->cgInterceptedActive[slot] ? 1 : 0;
}

// ============================================================================
// Unified 3-Button Independent Short-Press + Long-Press State Machine
// ============================================================================

static inline void sheng_pen_key_engine_init(ShengPenKeyEngine *eng) {
    if (!eng) return;
    memset(eng, 0, sizeof(*eng));
}

static inline int sheng_pen_key_engine_is_hold_scroll_active(const ShengPenKeyEngine *eng) {
    if (!eng) return 0;
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        if (eng->slots[s].active &&
            eng->slots[s].continuousActive &&
            eng->slots[s].activeContinuousAction == SHENG_ACT_HOLD_SCROLL) {
            return 1;
        }
    }
    return 0;
}

static inline void sheng_pen_key_engine_on_down(ShengPenKeyEngine *eng,
                                                const ShengPenProfile *profile,
                                                ShengPenKeySlot slot,
                                                int is_auto_repeat,
                                                uint64_t now_ms,
                                                ShengPenKeyEngineOutput *out) {
    ShengPenKeyEngineOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS || is_auto_repeat) {
        if (out) *out = res;
        return;
    }

    ShengPenKeySlotState *st = &eng->slots[slot];
    if (st->active) {
        if (out) *out = res;
        return;
    }

    const ShengPenKeyBinding *b = &profile->keys[slot];

    st->active = 1u;
    st->longFired = 0u;
    st->instantFired = 0u;
    st->continuousActive = 0u;
    st->activeContinuousAction = SHENG_ACT_NONE;
    st->downMs = now_ms;
    st->generation++;

    // Case 3 (shortAction == NONE && longAction == NONE):
    // Track slot.active = 1 during physical hold (so Focus key hold still
    // informs air-mouse suppression and B2-1 r2 resync), emitting NONE.
    if (b->shortAction == SHENG_ACT_NONE && b->longAction == SHENG_ACT_NONE) {
        st->instantFired = 1u;
        if (out) *out = res;
        return;
    }

    // Case 1 (longAction == NONE && continuous shortAction):
    // Zero-latency 0 ms instant fire on KeyDown for continuous scroll / hold-scroll.
    if (b->longAction == SHENG_ACT_NONE &&
        sheng_pen_action_is_continuous((uint8_t)b->shortAction)) {
        st->instantFired = 1u;
        res.action = b->shortAction;
        sheng_pen_copy_str(res.targetProfileId, sizeof(res.targetProfileId), b->shortTargetProfileId);

        if (sheng_pen_action_is_scroll_glide(b->shortAction)) {
            st->continuousActive = 1u;
            st->activeContinuousAction = b->shortAction;
            res.cmd = SHENG_KEY_CMD_START_GLIDE_HOLD;
        } else {
            st->continuousActive = 1u;
            st->activeContinuousAction = SHENG_ACT_HOLD_SCROLL;
            res.cmd = SHENG_KEY_CMD_START_HOLD_SCROLL;
        }
    } else {
        // Case 2 (longAction != NONE OR discrete shortAction with longAction == NONE):
        // Arm long-press timer for profile->longPressMs. If held >= longPressMs
        // with longAction == NONE, timer silently cancels the pending short press.
        res.startTimer = 1u;
        res.timerGeneration = st->generation;
        res.timerDelayMs = sheng_pen_clamp_u32(
            profile->longPressMs, SHENG_PEN_LONG_PRESS_MIN_MS, SHENG_PEN_LONG_PRESS_MAX_MS);
    }

    if (out) *out = res;
}

static inline void sheng_pen_key_engine_on_timer(ShengPenKeyEngine *eng,
                                                 const ShengPenProfile *profile,
                                                 ShengPenKeySlot slot,
                                                 uint64_t generation,
                                                 ShengPenKeyEngineOutput *out) {
    ShengPenKeyEngineOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) {
        if (out) *out = res;
        return;
    }

    ShengPenKeySlotState *st = &eng->slots[slot];
    if (!st->active || st->longFired || st->instantFired || st->generation != generation) {
        if (out) *out = res;
        return;
    }

    const ShengPenKeyBinding *b = &profile->keys[slot];
    st->longFired = 1u;
    if (b->longAction == SHENG_ACT_NONE) {
        if (out) *out = res;
        return;
    }

    res.action = b->longAction;
    sheng_pen_copy_str(res.targetProfileId, sizeof(res.targetProfileId), b->longTargetProfileId);

    if (sheng_pen_action_is_scroll_glide(b->longAction)) {
        st->continuousActive = 1u;
        st->activeContinuousAction = b->longAction;
        res.cmd = SHENG_KEY_CMD_START_GLIDE_HOLD;
    } else if (b->longAction == SHENG_ACT_HOLD_SCROLL) {
        st->continuousActive = 1u;
        st->activeContinuousAction = SHENG_ACT_HOLD_SCROLL;
        res.cmd = SHENG_KEY_CMD_START_HOLD_SCROLL;
    } else {
        res.cmd = SHENG_KEY_CMD_FIRE_DISCRETE;
    }

    if (out) *out = res;
}

static inline void sheng_pen_key_engine_on_up(ShengPenKeyEngine *eng,
                                              const ShengPenProfile *profile,
                                              ShengPenKeySlot slot,
                                              uint64_t now_ms,
                                              ShengPenKeyEngineOutput *out) {
    ShengPenKeyEngineOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile || slot <= SHENG_PEN_KEY_NONE || slot >= SHENG_PEN_KEY_SLOTS) {
        if (out) *out = res;
        return;
    }

    ShengPenKeySlotState *st = &eng->slots[slot];
    if (!st->active) {
        if (out) *out = res;
        return;
    }

    const uint8_t was_instant = st->instantFired;
    const uint8_t was_long    = st->longFired;
    const uint8_t was_cont    = st->continuousActive;
    const ShengPenAction cont_act = st->activeContinuousAction;
    const uint64_t held_ms    = (now_ms >= st->downMs) ? (now_ms - st->downMs) : 0ull;

    st->active = 0u;
    st->longFired = 0u;
    st->instantFired = 0u;
    st->continuousActive = 0u;
    st->activeContinuousAction = SHENG_ACT_NONE;
    st->generation++;

    if (!was_instant) {
        res.cancelTimer = 1u;
    }

    if (was_cont) {
        res.action = cont_act;
        if (sheng_pen_action_is_scroll_glide(cont_act)) {
            res.cmd = SHENG_KEY_CMD_STOP_GLIDE_HOLD;
        } else if (cont_act == SHENG_ACT_HOLD_SCROLL) {
            res.cmd = SHENG_KEY_CMD_STOP_HOLD_SCROLL;
        }
        if (out) *out = res;
        return;
    }

    if (was_instant || was_long) {
        // Already dispatched cleanly; never double-fire on release.
        if (out) *out = res;
        return;
    }

    const ShengPenKeyBinding *b = &profile->keys[slot];
    const uint32_t threshold = sheng_pen_clamp_u32(
        profile->longPressMs, SHENG_PEN_LONG_PRESS_MIN_MS, SHENG_PEN_LONG_PRESS_MAX_MS);

    if (held_ms >= (uint64_t)threshold) {
        // Delayed timer race: key was held >= longPressMs before release.
        // When longAction == NONE, silently do nothing (never fall back to shortAction!).
        if (b->longAction != SHENG_ACT_NONE) {
            res.action = b->longAction;
            sheng_pen_copy_str(res.targetProfileId, sizeof(res.targetProfileId), b->longTargetProfileId);
            if (sheng_pen_action_is_scroll_glide(b->longAction)) {
                // Fire a crisp single smooth impulse so it never stays stuck after KeyUp
                res.cmd = SHENG_KEY_CMD_FIRE_GLIDE_IMPULSE;
            } else if (b->longAction == SHENG_ACT_HOLD_SCROLL) {
                res.cmd = SHENG_KEY_CMD_NONE;
            } else {
                res.cmd = SHENG_KEY_CMD_FIRE_DISCRETE;
            }
        }
    } else if (b->shortAction != SHENG_ACT_NONE) {
        // Short press released before longPressMs
        res.action = b->shortAction;
        sheng_pen_copy_str(res.targetProfileId, sizeof(res.targetProfileId), b->shortTargetProfileId);
        if (sheng_pen_action_is_scroll_glide(b->shortAction)) {
            // Short scroll while longAction != NONE -> crisp ~360px eased impulse!
            res.cmd = SHENG_KEY_CMD_FIRE_GLIDE_IMPULSE;
        } else if (b->shortAction == SHENG_ACT_HOLD_SCROLL) {
            res.cmd = SHENG_KEY_CMD_NONE;
        } else {
            res.cmd = SHENG_KEY_CMD_FIRE_DISCRETE;
        }
    }

    if (out) *out = res;
}

static inline void sheng_pen_key_engine_reset_all(ShengPenKeyEngine *eng,
                                                  uint8_t *out_cancel_timers,
                                                  uint8_t *out_stop_glide,
                                                  uint8_t *out_stop_hold_scroll) {
    uint8_t cancel_timers = 0u;
    uint8_t stop_glide = 0u;
    uint8_t stop_hold = 0u;
    if (eng) {
        for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
            ShengPenKeySlotState *st = &eng->slots[s];
            if (st->active) {
                cancel_timers = 1u;
                if (st->continuousActive) {
                    if (sheng_pen_action_is_scroll_glide(st->activeContinuousAction)) {
                        stop_glide = 1u;
                    } else if (st->activeContinuousAction == SHENG_ACT_HOLD_SCROLL) {
                        stop_hold = 1u;
                    }
                }
            }
            st->active = 0u;
            st->longFired = 0u;
            st->instantFired = 0u;
            st->continuousActive = 0u;
            st->activeContinuousAction = SHENG_ACT_NONE;
            st->downMs = 0ull;
            st->generation++;
        }
    }
    if (out_cancel_timers)    *out_cancel_timers = cancel_timers;
    if (out_stop_glide)       *out_stop_glide = stop_glide;
    if (out_stop_hold_scroll) *out_stop_hold_scroll = stop_hold;
}

// ============================================================================
// Focus Key IMU Air-Mouse Default-OFF Suppression Classifier
// ============================================================================

// Decide whether a kCGEventMouseMoved event should be suppressed as Xiaomi
// Focus Pen BLE Report ID 1 IMU air-mouse cursor drift.
// Returns 1 to suppress, 0 to pass through untouched.
static inline int sheng_pen_should_suppress_air_mouse(int enable_focus_air_mouse,
                                                      int is_tablet_point_event,
                                                      int pen_touching_screen,
                                                      int focus_key_held,
                                                      uint64_t now_ns,
                                                      uint64_t last_pen_air_mouse_ns) {
    if (enable_focus_air_mouse) return 0;
    if (is_tablet_point_event || pen_touching_screen) return 0;
    if (focus_key_held) return 1;
    if (last_pen_air_mouse_ns > 0ull &&
        now_ns >= last_pen_air_mouse_ns &&
        (now_ns - last_pen_air_mouse_ns) <= SHENG_PEN_AIR_MOUSE_SUPPRESS_NS) {
        return 1;
    }
    return 0;
}

static inline void sheng_pen_air_mouse_anchor_reset(ShengPenAirMouseAnchor *anchor) {
    if (!anchor) return;
    memset(anchor, 0, sizeof(*anchor));
}

static inline void sheng_pen_air_mouse_anchor_clear_latch(ShengPenAirMouseAnchor *anchor) {
    if (!anchor) return;
    anchor->anchorLatched = 0u;
    anchor->anchorX = 0.0;
    anchor->anchorY = 0.0;
}

static inline void sheng_pen_air_mouse_anchor_record_normal(ShengPenAirMouseAnchor *anchor,
                                                            double x,
                                                            double y) {
    if (!anchor) return;
    anchor->anchorLatched = 0u;
    anchor->anchorX = 0.0;
    anchor->anchorY = 0.0;
    if (isfinite(x) && isfinite(y)) {
        anchor->hasLastNormal = 1u;
        anchor->lastNormalX = x;
        anchor->lastNormalY = y;
    }
}

// Evaluate one kCGEventMouseMoved against the Focus Air-Mouse suppression filter
// and maintain the exact pre-movement cursor anchor so macOS WindowServer can
// visually freeze the hardware cursor via CGWarpMouseCursorPosition(anchor).
static inline void sheng_pen_air_mouse_filter_step(ShengPenAirMouseAnchor *anchor,
                                                   int enable_focus_air_mouse,
                                                   int is_tablet_point_event,
                                                   int pen_touching_screen,
                                                   int focus_key_held,
                                                   uint64_t now_ns,
                                                   uint64_t last_pen_air_mouse_ns,
                                                   double loc_x,
                                                   double loc_y,
                                                   int64_t delta_x,
                                                   int64_t delta_y,
                                                   ShengPenAirMouseFilterOutput *out) {
    ShengPenAirMouseFilterOutput res;
    memset(&res, 0, sizeof(res));

    const int suppress = sheng_pen_should_suppress_air_mouse(
        enable_focus_air_mouse,
        is_tablet_point_event,
        pen_touching_screen,
        focus_key_held,
        now_ns,
        last_pen_air_mouse_ns);

    if (!suppress) {
        if (anchor) {
            sheng_pen_air_mouse_anchor_record_normal(anchor, loc_x, loc_y);
        }
        if (out) *out = res;
        return;
    }

    res.suppress = 1u;
    if (anchor) {
        if (!anchor->anchorLatched) {
            double ax = loc_x;
            double ay = loc_y;
            if (anchor->hasLastNormal &&
                isfinite(anchor->lastNormalX) &&
                isfinite(anchor->lastNormalY)) {
                ax = anchor->lastNormalX;
                ay = anchor->lastNormalY;
            } else if (isfinite(loc_x) && isfinite(loc_y)) {
                const double pre_x = loc_x - (double)delta_x;
                const double pre_y = loc_y - (double)delta_y;
                if (isfinite(pre_x) && isfinite(pre_y)) {
                    ax = pre_x;
                    ay = pre_y;
                }
            }
            if (isfinite(ax) && isfinite(ay)) {
                anchor->anchorLatched = 1u;
                anchor->anchorX = ax;
                anchor->anchorY = ay;
            }
        }
        if (anchor->anchorLatched &&
            isfinite(anchor->anchorX) &&
            isfinite(anchor->anchorY)) {
            res.warp = 1u;
            res.warpX = anchor->anchorX;
            res.warpY = anchor->anchorY;
        }
    } else if (isfinite(loc_x) && isfinite(loc_y)) {
        const double pre_x = loc_x - (double)delta_x;
        const double pre_y = loc_y - (double)delta_y;
        res.warp = 1u;
        res.warpX = isfinite(pre_x) ? pre_x : loc_x;
        res.warpY = isfinite(pre_y) ? pre_y : loc_y;
    }

    if (out) *out = res;
}

// ============================================================================
// Bundle ID CSV & AXRole Bypass Classifiers
// ============================================================================

static inline char sheng_pen_ascii_lower(char c) {
    return (c >= 'A' && c <= 'Z') ? (char)(c + ('a' - 'A')) : c;
}

static inline int sheng_pen_str_ieq_n(const char *a, size_t alen, const char *b) {
    if (!a || !b) return 0;
    size_t blen = strlen(b);
    if (alen != blen) return 0;
    for (size_t i = 0; i < alen; ++i) {
        if (sheng_pen_ascii_lower(a[i]) != sheng_pen_ascii_lower(b[i])) return 0;
    }
    return 1;
}

static inline int sheng_pen_bundle_in_csv(const char *csv, const char *bundle_id) {
    if (!csv || !bundle_id || !bundle_id[0]) return 0;
    const char *p = csv;
    while (*p) {
        while (*p == ' ' || *p == '\t' || *p == ',' || *p == ';' || *p == '\r' || *p == '\n') ++p;
        if (!*p) break;
        const char *start = p;
        while (*p && *p != ',' && *p != ';' && *p != '\r' && *p != '\n') ++p;
        const char *end = p;
        while (end > start && (end[-1] == ' ' || end[-1] == '\t')) --end;
        if (end > start && sheng_pen_str_ieq_n(start, (size_t)(end - start), bundle_id)) {
            return 1;
        }
    }
    return 0;
}

static inline int sheng_pen_ax_role_is_interactive_bypass(const char *ax_role) {
    static const char *const kBypassRoles[] = {
        "AXSlider",
        "AXScrollBar",
        "AXValueIndicator",
        "AXSplitter",
        "AXTitleBar",
        "AXCloseButton",
        "AXMinimizeButton",
        "AXZoomButton",
        "AXFullScreenButton",
        "AXToolbar",
        "AXMenuBar",
        "AXMenuBarItem",
        "AXMenu",
        "AXMenuItem",
        "AXDockItem",
        "AXTab",
        "AXRadioButton",
        "AXPopUpButton",
        "AXComboBox",
        "AXCheckBox",
        "AXColorWell",
        "AXIncrementor",
        "AXTextField",
        "AXSearchField",
        "AXSecureTextField",
        "AXGrowArea",
        "AXHandle",
        "AXRulerMarker"
    };
    if (!ax_role || !ax_role[0]) return 0;
    const size_t n = sizeof(kBypassRoles) / sizeof(kBypassRoles[0]);
    for (size_t i = 0; i < n; ++i) {
        if (strcmp(ax_role, kBypassRoles[i]) == 0) return 1;
    }
    return 0;
}

static inline ShengPenDragDecision sheng_pen_should_intercept_drag(
    const ShengPenProfile *profile,
    int is_stylus_event,
    int hold_scroll_key_down,
    int modifier_bypass,
    const char *target_bundle_id,
    const char *ax_role,
    int ax_is_editable_text) {
    if (!profile) return SHENG_DRAG_PASSTHROUGH;

    // 1. Explicit hold-scroll side button always takes priority (even in creative apps
    //    when the user deliberately holds the designated pan/scroll side button).
    if (hold_scroll_key_down &&
        (profile->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON ||
         profile->scrollMode == SHENG_PEN_SCROLL_TOUCH_DRAG ||
         sheng_pen_profile_has_hold_scroll_button(profile))) {
        return SHENG_DRAG_HOLD_SCROLL;
    }

    // 2. Smart Touch-Drag Scroll mode only; never touch trackpad/mouse events.
    if (profile->scrollMode != SHENG_PEN_SCROLL_TOUCH_DRAG) return SHENG_DRAG_PASSTHROUGH;
    if (!is_stylus_event) return SHENG_DRAG_PASSTHROUGH;
    if (modifier_bypass) return SHENG_DRAG_PASSTHROUGH;
    if (sheng_pen_bundle_in_csv(profile->bypassBundles, target_bundle_id)) return SHENG_DRAG_PASSTHROUGH;
    if (ax_is_editable_text) return SHENG_DRAG_PASSTHROUGH;
    if (sheng_pen_ax_role_is_interactive_bypass(ax_role)) return SHENG_DRAG_PASSTHROUGH;

    return SHENG_DRAG_SMART_SCROLL;
}

// ============================================================================
// Synthetic Double-Click Tracker (450 ms, <= 6 pt)
// ============================================================================

static inline void sheng_pen_click_tracker_init(ShengPenClickTracker *ct) {
    if (!ct) return;
    memset(ct, 0, sizeof(*ct));
}

static inline int32_t sheng_pen_click_tracker_next(ShengPenClickTracker *ct,
                                                   double x,
                                                   double y,
                                                   uint64_t now_ms) {
    if (!ct) return 1;
    const double dist = hypot(x - ct->lastClickX, y - ct->lastClickY);
    if (ct->lastClickMs > 0ull &&
        now_ms >= ct->lastClickMs &&
        (now_ms - ct->lastClickMs) <= SHENG_PEN_DBLCLICK_WINDOW_MS &&
        dist <= SHENG_PEN_DBLCLICK_MAX_DIST_PX) {
        ct->clickCount = (ct->clickCount < 3) ? (ct->clickCount + 1) : 1;
    } else {
        ct->clickCount = 1;
    }
    ct->lastClickMs = now_ms;
    ct->lastClickX = x;
    ct->lastClickY = y;
    return ct->clickCount;
}

// ============================================================================
// Pure Tap-vs-Drag, Continuous Scroll Phases & Sliding-Window Inertia Engine
// ============================================================================

static inline void sheng_pen_scroll_vel_reset(ShengPenScrollEngine *eng) {
    if (!eng) return;
    eng->velHistHead = 0u;
    eng->velHistCount = 0u;
    eng->velX = 0.0;
    eng->velY = 0.0;
}

static inline void sheng_pen_scroll_vel_push(ShengPenScrollEngine *eng,
                                             uint64_t ts_ms,
                                             double dx,
                                             double dy) {
    if (!eng) return;
    eng->velHist[eng->velHistHead].tsMs = ts_ms;
    eng->velHist[eng->velHistHead].dx = dx;
    eng->velHist[eng->velHistHead].dy = dy;
    eng->velHistHead = (eng->velHistHead + 1u) % SHENG_PEN_VEL_HISTORY_CAP;
    if (eng->velHistCount < SHENG_PEN_VEL_HISTORY_CAP) {
        eng->velHistCount++;
    }
}

static inline void sheng_pen_scroll_compute_launch_velocity(const ShengPenScrollEngine *eng,
                                                            uint64_t now_ms,
                                                            double *out_vx,
                                                            double *out_vy) {
    double vx = 0.0;
    double vy = 0.0;
    if (!eng || eng->velHistCount == 0u ||
        (now_ms >= eng->lastMoveMs &&
         (now_ms - eng->lastMoveMs) > SHENG_PEN_STALE_MOVE_PAUSE_MS)) {
        if (out_vx) *out_vx = 0.0;
        if (out_vy) *out_vy = 0.0;
        return;
    }

    const uint32_t newest_idx =
        (eng->velHistHead + SHENG_PEN_VEL_HISTORY_CAP - 1u) % SHENG_PEN_VEL_HISTORY_CAP;
    const uint64_t newest_ts = eng->velHist[newest_idx].tsMs;

    double sum_dx = 0.0;
    double sum_dy = 0.0;
    uint64_t span_start_ts = eng->scrollStartMs;

    for (uint32_t k = 0u; k < eng->velHistCount; ++k) {
        const uint32_t idx =
            (eng->velHistHead + SHENG_PEN_VEL_HISTORY_CAP - 1u - k) % SHENG_PEN_VEL_HISTORY_CAP;
        const ShengPenScrollSample *s = &eng->velHist[idx];
        if (s->tsMs > newest_ts) continue;
        if ((newest_ts - s->tsMs) > SHENG_PEN_VEL_WINDOW_MS) {
            span_start_ts = s->tsMs;
            break;
        }
        sum_dx += s->dx;
        sum_dy += s->dy;
        if (k + 1u == eng->velHistCount && eng->velHistCount == SHENG_PEN_VEL_HISTORY_CAP) {
            if (s->tsMs > span_start_ts && s->tsMs < newest_ts) {
                span_start_ts = s->tsMs;
            }
        }
    }

    uint64_t span_ms = (newest_ts > span_start_ts) ? (newest_ts - span_start_ts) : 0ull;
    if (span_ms < SHENG_PEN_VEL_MIN_SPAN_MS) {
        span_ms = SHENG_PEN_VEL_MIN_SPAN_MS;
    }
    const double span_sec = sheng_pen_clamp_d((double)span_ms / 1000.0,
                                              (double)SHENG_PEN_VEL_MIN_SPAN_MS / 1000.0,
                                              0.120);
    vx = sum_dx / span_sec;
    vy = sum_dy / span_sec;

    const double speed = hypot(vx, vy);
    if (speed > SHENG_PEN_INERTIA_MAX_VEL && speed > 0.0) {
        const double scale = SHENG_PEN_INERTIA_MAX_VEL / speed;
        vx *= scale;
        vy *= scale;
    }

    if (out_vx) *out_vx = vx;
    if (out_vy) *out_vy = vy;
}

static inline void sheng_pen_scroll_engine_init(ShengPenScrollEngine *eng) {
    if (!eng) return;
    memset(eng, 0, sizeof(*eng));
    eng->state = SHENG_SCROLL_STATE_IDLE;
}

static inline void sheng_pen_scroll_cancel_inertia(ShengPenScrollEngine *eng,
                                                   ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (eng && eng->state == SHENG_SCROLL_STATE_INERTIA) {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->velX = 0.0;
        eng->velY = 0.0;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        res.stopInertiaTimer = 1u;
        if (eng->momentumPhaseOpen) {
            eng->momentumPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDx = 0;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
            res.momentumPhase = SHENG_MOMENTUM_END;
        }
    }
    if (out) *out = res;
}

static inline void sheng_pen_scroll_on_proximity_leave(ShengPenScrollEngine *eng,
                                                       uint64_t now_ms,
                                                       ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng) {
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_PENDING) {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->holdHoverMode = 0u;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
    } else if (eng->state == SHENG_SCROLL_STATE_SCROLLING) {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->holdHoverMode = 0u;
        eng->lastScrollEndMs = now_ms;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
        if (eng->scrollPhaseOpen) {
            eng->scrollPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDx = 0;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
            res.momentumPhase = SHENG_MOMENTUM_NONE;
        }
    }

    if (out) *out = res;
}

static inline void sheng_pen_scroll_on_cancel_all(ShengPenScrollEngine *eng,
                                                  ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng) {
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_INERTIA) {
        res.stopInertiaTimer = 1u;
    }
    if (eng->scrollPhaseOpen) {
        eng->scrollPhaseOpen = 0u;
        res.emitScroll = 1u;
        res.scrollDx = 0;
        res.scrollDy = 0;
        res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
        res.momentumPhase = SHENG_MOMENTUM_NONE;
    } else if (eng->momentumPhaseOpen) {
        eng->momentumPhaseOpen = 0u;
        res.emitScroll = 1u;
        res.scrollDx = 0;
        res.scrollDy = 0;
        res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
        res.momentumPhase = SHENG_MOMENTUM_END;
    }

    eng->state = SHENG_SCROLL_STATE_IDLE;
    eng->holdHoverMode = 0u;
    eng->accumX = 0.0;
    eng->accumY = 0.0;
    sheng_pen_scroll_vel_reset(eng);

    if (out) *out = res;
}

static inline void sheng_pen_scroll_extract_drag_pixels(ShengPenScrollEngine *eng,
                                                        ShengPenScrollOutput *out) {
    int32_t ix = (int32_t)trunc(eng->accumX);
    int32_t iy = (int32_t)trunc(eng->accumY);
    eng->accumX -= (double)ix;
    eng->accumY -= (double)iy;
    if (ix != 0 || iy != 0) {
        out->emitScroll = 1u;
        out->scrollDx = ix;
        out->scrollDy = iy;
        if (!eng->scrollPhaseOpen) {
            eng->scrollPhaseOpen = 1u;
            out->scrollPhase = SHENG_SCROLL_PHASE_BEGAN;
        } else {
            out->scrollPhase = SHENG_SCROLL_PHASE_CHANGED;
        }
        out->momentumPhase = SHENG_MOMENTUM_NONE;
    }
}

static inline void sheng_pen_scroll_extract_pixels_raw(ShengPenScrollEngine *eng,
                                                       int32_t *out_ix,
                                                       int32_t *out_iy) {
    int32_t ix = (int32_t)trunc(eng->accumX);
    int32_t iy = (int32_t)trunc(eng->accumY);
    eng->accumX -= (double)ix;
    eng->accumY -= (double)iy;
    if (out_ix) *out_ix = ix;
    if (out_iy) *out_iy = iy;
}

static inline void sheng_pen_scroll_on_down(ShengPenScrollEngine *eng,
                                            const ShengPenProfile *profile,
                                            double x,
                                            double y,
                                            uint64_t now_ms,
                                            ShengPenDragDecision decision,
                                            ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile) {
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_INERTIA) {
        res.stopInertiaTimer = 1u;
        if (eng->momentumPhaseOpen) {
            eng->momentumPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDx = 0;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
            res.momentumPhase = SHENG_MOMENTUM_END;
        }
    } else if (eng->scrollPhaseOpen) {
        eng->scrollPhaseOpen = 0u;
        res.emitScroll = 1u;
        res.scrollDx = 0;
        res.scrollDy = 0;
        res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
        res.momentumPhase = SHENG_MOMENTUM_NONE;
    }

    sheng_pen_scroll_vel_reset(eng);
    eng->accumX = 0.0;
    eng->accumY = 0.0;
    eng->holdHoverMode = 0u;

    double eff_thresh = sheng_pen_clamp_d(
        profile->dragThresholdPx, SHENG_PEN_DRAG_THRESHOLD_MIN, SHENG_PEN_DRAG_THRESHOLD_MAX);
    if (decision == SHENG_DRAG_SMART_SCROLL &&
        eng->lastScrollEndMs > 0ull &&
        now_ms >= eng->lastScrollEndMs &&
        (now_ms - eng->lastScrollEndMs) <= SHENG_PEN_REFRACTORY_WINDOW_MS &&
        eff_thresh < SHENG_PEN_REFRACTORY_MIN_THRESH_PX) {
        eff_thresh = SHENG_PEN_REFRACTORY_MIN_THRESH_PX;
    }
    eng->activeDragThresholdPx = eff_thresh;

    if (decision == SHENG_DRAG_PASSTHROUGH) {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        res.consumeEvent = 0u;
    } else if (decision == SHENG_DRAG_HOLD_SCROLL) {
        eng->state = SHENG_SCROLL_STATE_SCROLLING;
        eng->downX = x;
        eng->downY = y;
        eng->lastX = x;
        eng->lastY = y;
        eng->scrollStartMs = now_ms;
        eng->lastMoveMs = now_ms;
        res.consumeEvent = 1u;
    } else {
        eng->state = SHENG_SCROLL_STATE_PENDING;
        eng->downX = x;
        eng->downY = y;
        eng->lastX = x;
        eng->lastY = y;
        eng->scrollStartMs = now_ms;
        eng->lastMoveMs = now_ms;
        res.consumeEvent = 1u;
    }

    if (out) *out = res;
}

static inline void sheng_pen_scroll_enter_inertia_or_idle(ShengPenScrollEngine *eng,
                                                          const ShengPenProfile *profile,
                                                          uint64_t now_ms,
                                                          ShengPenScrollOutput *res) {
    eng->lastScrollEndMs = now_ms;
    eng->holdHoverMode = 0u;

    if (eng->scrollPhaseOpen) {
        eng->scrollPhaseOpen = 0u;
        res->emitScroll = 1u;
        res->scrollDx = 0;
        res->scrollDy = 0;
        res->scrollPhase = SHENG_SCROLL_PHASE_ENDED;
        res->momentumPhase = SHENG_MOMENTUM_NONE;
    }

    double vx = 0.0, vy = 0.0;
    sheng_pen_scroll_compute_launch_velocity(eng, now_ms, &vx, &vy);
    const double speed = hypot(vx, vy);
    if (profile->momentumEnabled && speed >= SHENG_PEN_INERTIA_MIN_START_VEL) {
        eng->state = SHENG_SCROLL_STATE_INERTIA;
        eng->velX = vx;
        eng->velY = vy;
        eng->lastInertiaMs = now_ms;
        eng->momentumPhaseOpen = 0u;
        res->startInertiaTimer = 1u;
    } else {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
    }
}

static inline void sheng_pen_scroll_on_move(ShengPenScrollEngine *eng,
                                            const ShengPenProfile *profile,
                                            double x,
                                            double y,
                                            uint64_t now_ms,
                                            int is_dragged,
                                            int hold_scroll_key_down,
                                            ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile) {
        if (out) *out = res;
        return;
    }

    const double sens = sheng_pen_clamp_d(
        profile->scrollSpeed, SHENG_PEN_SENSITIVITY_MIN, SHENG_PEN_SENSITIVITY_MAX);
    const double sign = profile->naturalScroll ? 1.0 : -1.0;

    if (eng->state == SHENG_SCROLL_STATE_IDLE) {
        if (!is_dragged && hold_scroll_key_down &&
            (profile->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON ||
             profile->scrollMode == SHENG_PEN_SCROLL_TOUCH_DRAG ||
             sheng_pen_profile_has_hold_scroll_button(profile))) {
            eng->state = SHENG_SCROLL_STATE_SCROLLING;
            eng->holdHoverMode = 1u;
            eng->downX = x;
            eng->downY = y;
            eng->lastX = x;
            eng->lastY = y;
            eng->scrollStartMs = now_ms;
            eng->lastMoveMs = now_ms;
            eng->accumX = 0.0;
            eng->accumY = 0.0;
            sheng_pen_scroll_vel_reset(eng);
        }
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_INERTIA) {
        if (!is_dragged && hold_scroll_key_down) {
            res.stopInertiaTimer = 1u;
            if (eng->momentumPhaseOpen) {
                eng->momentumPhaseOpen = 0u;
                res.emitScroll = 1u;
                res.scrollDx = 0;
                res.scrollDy = 0;
                res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
                res.momentumPhase = SHENG_MOMENTUM_END;
            }
            eng->state = SHENG_SCROLL_STATE_SCROLLING;
            eng->holdHoverMode = 1u;
            eng->downX = x;
            eng->downY = y;
            eng->lastX = x;
            eng->lastY = y;
            eng->scrollStartMs = now_ms;
            eng->lastMoveMs = now_ms;
            eng->accumX = 0.0;
            eng->accumY = 0.0;
            sheng_pen_scroll_vel_reset(eng);
        }
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_PENDING) {
        if (!is_dragged && !eng->holdHoverMode) {
            // Missed LeftMouseUp: left button is no longer down -> self-heal cleanly to IDLE (B2-2).
            eng->state = SHENG_SCROLL_STATE_IDLE;
            eng->accumX = 0.0;
            eng->accumY = 0.0;
            sheng_pen_scroll_vel_reset(eng);
            if (out) *out = res;
            return;
        }
        res.consumeEvent = is_dragged ? 1u : 0u;
        const double total_dx = x - eng->downX;
        const double total_dy = y - eng->downY;
        const double dist = hypot(total_dx, total_dy);
        const double thresh = (eng->activeDragThresholdPx >= SHENG_PEN_DRAG_THRESHOLD_MIN)
            ? eng->activeDragThresholdPx
            : sheng_pen_clamp_d(profile->dragThresholdPx,
                                SHENG_PEN_DRAG_THRESHOLD_MIN,
                                SHENG_PEN_DRAG_THRESHOLD_MAX);
        if (dist < thresh) {
            if (out) *out = res;
            return;
        }
        eng->state = SHENG_SCROLL_STATE_SCROLLING;
        const double sdx = total_dx * sens * sign;
        const double sdy = total_dy * sens * sign;
        eng->accumX += sdx;
        eng->accumY += sdy;
        sheng_pen_scroll_vel_reset(eng);
        sheng_pen_scroll_vel_push(eng, now_ms, sdx, sdy);
        eng->lastX = x;
        eng->lastY = y;
        eng->lastMoveMs = now_ms;
        sheng_pen_scroll_extract_drag_pixels(eng, &res);
        if (out) *out = res;
        return;
    }

    // SHENG_SCROLL_STATE_SCROLLING
    if (!is_dragged && !eng->holdHoverMode) {
        // Missed LeftMouseUp or interleaved plain MouseMoved -> self-heal cleanly to IDLE (B2-2)
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->lastScrollEndMs = now_ms;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
        if (eng->scrollPhaseOpen) {
            eng->scrollPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDx = 0;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
            res.momentumPhase = SHENG_MOMENTUM_NONE;
        }
        if (out) *out = res;
        return;
    }
    if (eng->holdHoverMode && !hold_scroll_key_down) {
        sheng_pen_scroll_enter_inertia_or_idle(eng, profile, now_ms, &res);
        if (out) *out = res;
        return;
    }

    res.consumeEvent = is_dragged ? 1u : 0u;
    const double dx = x - eng->lastX;
    const double dy = y - eng->lastY;
    const double sdx = dx * sens * sign;
    const double sdy = dy * sens * sign;

    eng->accumX += sdx;
    eng->accumY += sdy;
    sheng_pen_scroll_vel_push(eng, now_ms, sdx, sdy);

    eng->lastX = x;
    eng->lastY = y;
    eng->lastMoveMs = now_ms;
    sheng_pen_scroll_extract_drag_pixels(eng, &res);
    if (out) *out = res;
}

// Guard B2-2 self-heal on kCGEventMouseMoved: while an active stylus drag scroll
// is in progress (PENDING/SCROLLING, !holdHoverMode), ignore stray non-stylus
// MouseMoved events (e.g. trackpad brush or BLE air-mouse) if the physical left
// mouse button is still pressed; only allow B2-2 self-heal when the left button
// is actually up or the move originated from the stylus hover stream.
static inline int sheng_pen_scroll_should_ignore_stray_move(const ShengPenScrollEngine *eng,
                                                            int is_dragged,
                                                            int hold_scroll_key_down,
                                                            int is_stylus_event,
                                                            int left_button_down) {
    if (!eng || is_dragged || hold_scroll_key_down || eng->holdHoverMode) return 0;
    if (eng->state != SHENG_SCROLL_STATE_PENDING &&
        eng->state != SHENG_SCROLL_STATE_SCROLLING) {
        return 0;
    }
    return (!is_stylus_event && left_button_down) ? 1 : 0;
}

static inline void sheng_pen_scroll_on_up(ShengPenScrollEngine *eng,
                                          const ShengPenProfile *profile,
                                          uint64_t now_ms,
                                          ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || !profile) {
        if (out) *out = res;
        return;
    }

    if (eng->state == SHENG_SCROLL_STATE_PENDING) {
        res.consumeEvent = 1u;
        res.emitClick = 1u;
        res.clickX = eng->downX;
        res.clickY = eng->downY;
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
    } else if (eng->state == SHENG_SCROLL_STATE_SCROLLING) {
        res.consumeEvent = eng->holdHoverMode ? 0u : 1u;
        sheng_pen_scroll_enter_inertia_or_idle(eng, profile, now_ms, &res);
    }

    if (out) *out = res;
}

static inline void sheng_pen_scroll_on_hold_key_released(ShengPenScrollEngine *eng,
                                                         const ShengPenProfile *profile,
                                                         uint64_t now_ms,
                                                         ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (eng && profile && eng->state == SHENG_SCROLL_STATE_SCROLLING && eng->holdHoverMode) {
        sheng_pen_scroll_enter_inertia_or_idle(eng, profile, now_ms, &res);
    }
    if (out) *out = res;
}

static inline void sheng_pen_scroll_on_inertia_tick(ShengPenScrollEngine *eng,
                                                    uint64_t now_ms,
                                                    ShengPenScrollOutput *out) {
    ShengPenScrollOutput res;
    memset(&res, 0, sizeof(res));
    if (!eng || eng->state != SHENG_SCROLL_STATE_INERTIA) {
        res.stopInertiaTimer = 1u;
        if (out) *out = res;
        return;
    }

    const double dt_ms = (now_ms > eng->lastInertiaMs) ? (double)(now_ms - eng->lastInertiaMs) : 8.0;
    const double dt_sec = sheng_pen_clamp_d(dt_ms / 1000.0, 0.001, 0.05);
    eng->lastInertiaMs = now_ms;

    eng->accumX += eng->velX * dt_sec;
    eng->accumY += eng->velY * dt_sec;
    int32_t ix = 0, iy = 0;
    sheng_pen_scroll_extract_pixels_raw(eng, &ix, &iy);

    const double decay = exp(-SHENG_PEN_INERTIA_DECAY_RATE * dt_sec);
    eng->velX *= decay;
    eng->velY *= decay;

    const double speed = hypot(eng->velX, eng->velY);
    if (speed < SHENG_PEN_INERTIA_STOP_VEL) {
        eng->state = SHENG_SCROLL_STATE_IDLE;
        eng->accumX = 0.0;
        eng->accumY = 0.0;
        sheng_pen_scroll_vel_reset(eng);
        res.stopInertiaTimer = 1u;
        if (eng->momentumPhaseOpen) {
            eng->momentumPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDx = 0;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
            res.momentumPhase = SHENG_MOMENTUM_END;
        }
    } else if (ix != 0 || iy != 0) {
        res.emitScroll = 1u;
        res.scrollDx = ix;
        res.scrollDy = iy;
        res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
        if (!eng->momentumPhaseOpen) {
            eng->momentumPhaseOpen = 1u;
            res.momentumPhase = SHENG_MOMENTUM_BEGIN;
        } else {
            res.momentumPhase = SHENG_MOMENTUM_CONTINUE;
        }
    }

    if (out) *out = res;
}

// ============================================================================
// Pure-C Button Smooth Scroll Glide (Both 0ms Continuous Hold & Crisp Impulse)
// ============================================================================

static inline void sheng_pen_btn_glide_init(ShengPenButtonGlide *g) {
    if (!g) return;
    memset(g, 0, sizeof(*g));
}

static inline void sheng_pen_btn_glide_cancel(ShengPenButtonGlide *g,
                                              ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (g) {
        if (g->active) {
            res.stopTimer = 1u;
        }
        if (g->phaseOpen) {
            g->phaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
            res.momentumPhase = SHENG_MOMENTUM_NONE;
        } else if (g->momentumPhaseOpen) {
            g->momentumPhaseOpen = 0u;
            res.emitScroll = 1u;
            res.scrollDy = 0;
            res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
            res.momentumPhase = SHENG_MOMENTUM_END;
        }
        g->active = 0u;
        g->held = 0u;
        g->startMs = 0ull;
        g->lastTickMs = 0ull;
        g->durationMs = 0ull;
        g->targetDy = 0;
        g->emittedDy = 0;
        g->accumDy = 0.0;
        g->holdVel = 0.0;
        g->coastDecay = 0.0;
    }
    if (out) *out = res;
}

// Start a one-shot eased ~360pt smooth page-scroll impulse (~144 ms, BEGAN->CHANGED->ENDED).
// Used when SCROLL_DOWN/SCROLL_UP is fired as a short press on a button that also has a longAction.
static inline void sheng_pen_btn_glide_start_impulse(ShengPenButtonGlide *g,
                                                     int scroll_down,
                                                     uint64_t now_ms,
                                                     ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (!g) {
        if (out) *out = res;
        return;
    }

    if (g->phaseOpen) {
        g->phaseOpen = 0u;
        res.emitCancelPrev = 1u;
        res.prevClosePhase = SHENG_SCROLL_PHASE_ENDED;
        res.prevCloseMomentumPhase = SHENG_MOMENTUM_NONE;
    } else if (g->momentumPhaseOpen) {
        g->momentumPhaseOpen = 0u;
        res.emitCancelPrev = 1u;
        res.prevClosePhase = SHENG_SCROLL_PHASE_NONE;
        res.prevCloseMomentumPhase = SHENG_MOMENTUM_END;
    }

    g->active = 1u;
    g->phaseOpen = 0u;
    g->momentumPhaseOpen = 0u;
    g->held = 0u;
    g->mode = SHENG_GLIDE_MODE_IMPULSE;
    g->scrollDown = scroll_down ? 1 : 0;
    g->scrollSpeed = 1.0;
    g->startMs = now_ms;
    g->lastTickMs = now_ms;
    g->durationMs = SHENG_PEN_BTN_GLIDE_DURATION_MS;
    g->targetDy = scroll_down ? -(int32_t)SHENG_PEN_BTN_GLIDE_TOTAL_PT
                              :  (int32_t)SHENG_PEN_BTN_GLIDE_TOTAL_PT;
    g->emittedDy = 0;
    g->accumDy = 0.0;
    g->holdVel = 0.0;
    g->coastDecay = SHENG_PEN_BTN_HOLD_RELEASE_DECAY;
    res.startTimer = 1u;

    if (out) *out = res;
}

// Start a 0 ms instant continuous smooth scroll glide while button is held.
// Emits immediate initial BEGAN pixel step on KeyDown and glides smoothly until stop_hold/cancel.
static inline void sheng_pen_btn_glide_start_hold(ShengPenButtonGlide *g,
                                                  int scroll_down,
                                                  double scroll_speed,
                                                  uint64_t now_ms,
                                                  ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (!g) {
        if (out) *out = res;
        return;
    }

    if (g->phaseOpen) {
        g->phaseOpen = 0u;
        res.emitCancelPrev = 1u;
        res.prevClosePhase = SHENG_SCROLL_PHASE_ENDED;
        res.prevCloseMomentumPhase = SHENG_MOMENTUM_NONE;
    } else if (g->momentumPhaseOpen) {
        g->momentumPhaseOpen = 0u;
        res.emitCancelPrev = 1u;
        res.prevClosePhase = SHENG_SCROLL_PHASE_NONE;
        res.prevCloseMomentumPhase = SHENG_MOMENTUM_END;
    }

    const double spd = sheng_pen_clamp_d(scroll_speed, SHENG_PEN_SENSITIVITY_MIN, SHENG_PEN_SENSITIVITY_MAX);
    const int32_t init_dy = scroll_down ? -SHENG_PEN_BTN_HOLD_INITIAL_STEP_PT : SHENG_PEN_BTN_HOLD_INITIAL_STEP_PT;

    g->active = 1u;
    g->phaseOpen = 1u;
    g->momentumPhaseOpen = 0u;
    g->held = 1u;
    g->mode = SHENG_GLIDE_MODE_HOLD;
    g->scrollDown = scroll_down ? 1 : 0;
    g->scrollSpeed = spd;
    g->startMs = now_ms;
    g->lastTickMs = now_ms;
    g->durationMs = 0ull;
    g->targetDy = 0;
    g->emittedDy = init_dy;
    g->accumDy = 0.0;
    g->holdVel = (scroll_down ? -1.0 : 1.0) * SHENG_PEN_BTN_HOLD_MIN_VEL_PTS * spd;
    g->coastDecay = SHENG_PEN_BTN_HOLD_RELEASE_DECAY;

    res.emitScroll = 1u;
    res.scrollDy = init_dy;
    res.scrollPhase = SHENG_SCROLL_PHASE_BEGAN;
    res.momentumPhase = SHENG_MOMENTUM_NONE;
    res.startTimer = 1u;

    if (out) *out = res;
}

// Transition continuous held glide cleanly from active scroll phase (ENDED, 0)
// into a native macOS momentum coast tail (MOMENTUM_BEGIN -> CONTINUE -> END).
// Never accelerates holdVel above the held velocity (fixes low-speed inversion),
// and tunes coastDecay on quick taps (< 160 ms) to complete smoothly toward
// >= 360 pt * scrollSpeed.
static inline void sheng_pen_btn_glide_stop_hold(ShengPenButtonGlide *g,
                                                 uint64_t now_ms,
                                                 ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (!g || !g->active || g->mode != SHENG_GLIDE_MODE_HOLD || !g->held) {
        if (out) *out = res;
        return;
    }

    const uint64_t elapsed_ms = (now_ms >= g->startMs) ? (now_ms - g->startMs) : 0ull;
    g->held = 0u;
    g->lastTickMs = now_ms;
    g->coastDecay = SHENG_PEN_BTN_HOLD_RELEASE_DECAY;

    if (elapsed_ms < SHENG_PEN_BTN_HOLD_QUICK_TAP_MS) {
        const double v0 = fabs(g->holdVel);
        const double desired_total = SHENG_PEN_BTN_GLIDE_TOTAL_PT * g->scrollSpeed;
        const double remaining = desired_total - fabs((double)g->emittedDy);
        if (remaining > 1.0 && v0 > SHENG_PEN_BTN_HOLD_STOP_VEL_PTS) {
            const double k = (v0 - SHENG_PEN_BTN_HOLD_STOP_VEL_PTS) / remaining;
            g->coastDecay = sheng_pen_clamp_d(
                k, SHENG_PEN_BTN_HOLD_MIN_COAST_DECAY, SHENG_PEN_BTN_HOLD_RELEASE_DECAY);
        }
    }

    if (g->phaseOpen) {
        g->phaseOpen = 0u;
        res.emitScroll = 1u;
        res.scrollDy = 0;
        res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
        res.momentumPhase = SHENG_MOMENTUM_NONE;
    }

    if (out) *out = res;
}

// Direction-matched stop for continuous held glide (L-1): if two buttons are held
// simultaneously (e.g., Lower then Upper), releasing the first button does NOT
// stop the second button's active opposite-direction glide.
static inline void sheng_pen_btn_glide_stop_hold_for_dir(ShengPenButtonGlide *g,
                                                         int scroll_down,
                                                         uint64_t now_ms,
                                                         ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (!g || !g->active || g->mode != SHENG_GLIDE_MODE_HOLD || !g->held) {
        if (out) *out = res;
        return;
    }
    if ((g->scrollDown != 0) != (scroll_down != 0)) {
        if (out) *out = res;
        return;
    }
    sheng_pen_btn_glide_stop_hold(g, now_ms, out);
}

static inline void sheng_pen_btn_glide_tick(ShengPenButtonGlide *g,
                                            uint64_t now_ms,
                                            ShengPenButtonGlideOutput *out) {
    ShengPenButtonGlideOutput res;
    memset(&res, 0, sizeof(res));
    if (!g || !g->active) {
        res.stopTimer = 1u;
        if (out) *out = res;
        return;
    }

    if (g->mode == SHENG_GLIDE_MODE_HOLD) {
        const double dt_ms = (now_ms > g->lastTickMs) ? (double)(now_ms - g->lastTickMs) : (double)SHENG_PEN_BTN_GLIDE_STEP_MS;
        const double dt_sec = sheng_pen_clamp_d(dt_ms / 1000.0, 0.001, 0.05);
        g->lastTickMs = now_ms;

        const double dir = g->scrollDown ? -1.0 : 1.0;
        if (g->held) {
            const double elapsed_ms = (now_ms >= g->startMs) ? (double)(now_ms - g->startMs) : 0.0;
            const double ramp = sheng_pen_clamp_d(elapsed_ms / SHENG_PEN_BTN_HOLD_RAMP_MS, 0.0, 1.0);
            const double vel_mag = (SHENG_PEN_BTN_HOLD_MIN_VEL_PTS +
                                    (SHENG_PEN_BTN_HOLD_MAX_VEL_PTS - SHENG_PEN_BTN_HOLD_MIN_VEL_PTS) * ramp) * g->scrollSpeed;
            g->holdVel = dir * vel_mag;

            g->accumDy += g->holdVel * dt_sec;
            const int32_t step = (int32_t)trunc(g->accumDy);
            g->accumDy -= (double)step;
            if (step != 0) {
                g->emittedDy += step;
                res.emitScroll = 1u;
                res.scrollDy = step;
                res.momentumPhase = SHENG_MOMENTUM_NONE;
                if (!g->phaseOpen) {
                    g->phaseOpen = 1u;
                    res.scrollPhase = SHENG_SCROLL_PHASE_BEGAN;
                } else {
                    res.scrollPhase = SHENG_SCROLL_PHASE_CHANGED;
                }
            }
            if (out) *out = res;
            return;
        }

        // Released: native macOS momentum coast tail (MOMENTUM_BEGIN -> CONTINUE -> END)
        g->accumDy += g->holdVel * dt_sec;
        const int32_t step = (int32_t)trunc(g->accumDy);
        g->accumDy -= (double)step;

        const double decay_rate = (g->coastDecay > 0.1) ? g->coastDecay : SHENG_PEN_BTN_HOLD_RELEASE_DECAY;
        g->holdVel *= exp(-decay_rate * dt_sec);

        if (fabs(g->holdVel) < SHENG_PEN_BTN_HOLD_STOP_VEL_PTS) {
            g->active = 0u;
            g->accumDy = 0.0;
            g->holdVel = 0.0;
            res.stopTimer = 1u;
            if (g->momentumPhaseOpen) {
                g->momentumPhaseOpen = 0u;
                res.emitScroll = 1u;
                res.scrollDy = 0;
                res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
                res.momentumPhase = SHENG_MOMENTUM_END;
            } else if (g->phaseOpen) {
                g->phaseOpen = 0u;
                res.emitScroll = 1u;
                res.scrollDy = 0;
                res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
                res.momentumPhase = SHENG_MOMENTUM_NONE;
            }
        } else if (step != 0) {
            g->emittedDy += step;
            res.emitScroll = 1u;
            res.scrollDy = step;
            res.scrollPhase = SHENG_SCROLL_PHASE_NONE;
            if (!g->momentumPhaseOpen) {
                g->momentumPhaseOpen = 1u;
                res.momentumPhase = SHENG_MOMENTUM_BEGIN;
            } else {
                res.momentumPhase = SHENG_MOMENTUM_CONTINUE;
            }
        }
        if (out) *out = res;
        return;
    }

    // SHENG_GLIDE_MODE_IMPULSE (~360 pt over ~144 ms ease-out cubic)
    const uint64_t dur = (g->durationMs > 0ull) ? g->durationMs : SHENG_PEN_BTN_GLIDE_DURATION_MS;
    const uint64_t elapsed = (now_ms >= g->startMs) ? (now_ms - g->startMs) : 0ull;

    if (elapsed >= dur) {
        if (g->emittedDy != g->targetDy) {
            const int32_t rem = g->targetDy - g->emittedDy;
            g->emittedDy = g->targetDy;
            res.emitScroll = 1u;
            res.scrollDy = rem;
            if (!g->phaseOpen) {
                g->phaseOpen = 1u;
                res.scrollPhase = SHENG_SCROLL_PHASE_BEGAN;
            } else {
                res.scrollPhase = SHENG_SCROLL_PHASE_CHANGED;
            }
        } else {
            g->active = 0u;
            res.stopTimer = 1u;
            if (g->phaseOpen) {
                g->phaseOpen = 0u;
                res.emitScroll = 1u;
                res.scrollDy = 0;
                res.scrollPhase = SHENG_SCROLL_PHASE_ENDED;
            }
        }
        if (out) *out = res;
        return;
    }

    const double u = (double)elapsed / (double)dur;
    const double inv = 1.0 - u;
    const double eased = 1.0 - inv * inv * inv;
    const int32_t desired = (int32_t)llround((double)g->targetDy * eased);
    const int32_t delta = desired - g->emittedDy;
    if (delta != 0) {
        g->emittedDy += delta;
        res.emitScroll = 1u;
        res.scrollDy = delta;
        if (!g->phaseOpen) {
            g->phaseOpen = 1u;
            res.scrollPhase = SHENG_SCROLL_PHASE_BEGAN;
        } else {
            res.scrollPhase = SHENG_SCROLL_PHASE_CHANGED;
        }
    }

    if (out) *out = res;
}

// ============================================================================
// Live Kernel Feel Sysctl Allowlist, Range Validator & Diff Batch Builder
// ============================================================================

static inline const char *sheng_pen_sysctl_canonical_name(ShengPenKernelSysctlId id) {
    switch (id) {
        case SHENG_SYSCTL_HOVER_MOVE: return "kern.unixnu_pen_hover_move";
        case SHENG_SYSCTL_LIFT_DROP:  return "kern.unixnu_pen_lift_drop";
        case SHENG_SYSCTL_TAP_SLOP:   return "kern.unixnu_pen_tap_slop";
        case SHENG_SYSCTL_PMAX:       return "kern.unixnu_pen_pmax";
        case SHENG_SYSCTL_NONE:
        default:                      return NULL;
    }
}

static inline ShengPenKernelSysctlId sheng_pen_sysctl_lookup(const char *key,
                                                             int32_t *out_min,
                                                             int32_t *out_max) {
    if (out_min) *out_min = 0;
    if (out_max) *out_max = 0;
    if (!key || !key[0]) return SHENG_SYSCTL_NONE;

    if (strcmp(key, "kern.unixnu_pen_hover_move") == 0) {
        if (out_min) *out_min = SHENG_PEN_SYSCTL_HOVER_MOVE_MIN;
        if (out_max) *out_max = SHENG_PEN_SYSCTL_HOVER_MOVE_MAX;
        return SHENG_SYSCTL_HOVER_MOVE;
    }
    if (strcmp(key, "kern.unixnu_pen_lift_drop") == 0) {
        if (out_min) *out_min = SHENG_PEN_SYSCTL_LIFT_DROP_MIN;
        if (out_max) *out_max = SHENG_PEN_SYSCTL_LIFT_DROP_MAX;
        return SHENG_SYSCTL_LIFT_DROP;
    }
    if (strcmp(key, "kern.unixnu_pen_tap_slop") == 0) {
        if (out_min) *out_min = SHENG_PEN_SYSCTL_TAP_SLOP_MIN;
        if (out_max) *out_max = SHENG_PEN_SYSCTL_TAP_SLOP_MAX;
        return SHENG_SYSCTL_TAP_SLOP;
    }
    if (strcmp(key, "kern.unixnu_pen_pmax") == 0) {
        if (out_min) *out_min = SHENG_PEN_SYSCTL_PMAX_MIN;
        if (out_max) *out_max = SHENG_PEN_SYSCTL_PMAX_MAX;
        return SHENG_SYSCTL_PMAX;
    }
    return SHENG_SYSCTL_NONE;
}

static inline int sheng_pen_sysctl_validate(const char *key,
                                            int32_t raw_val,
                                            ShengPenKernelSysctlId *out_id,
                                            int32_t *out_clamped) {
    if (out_id) *out_id = SHENG_SYSCTL_NONE;
    if (out_clamped) *out_clamped = 0;

    int32_t lo = 0, hi = 0;
    ShengPenKernelSysctlId id = sheng_pen_sysctl_lookup(key, &lo, &hi);
    if (id == SHENG_SYSCTL_NONE) return 0;

    if (out_id) *out_id = id;
    if (out_clamped) *out_clamped = sheng_pen_clamp_i32(raw_val, lo, hi);
    return (raw_val >= lo && raw_val <= hi) ? 1 : 0;
}

static inline int sheng_pen_sysctl_format_assignment(const char *key,
                                                     int32_t raw_val,
                                                     char *out_buf,
                                                     size_t out_cap) {
    if (!out_buf || out_cap == 0u) return 0;
    out_buf[0] = '\0';

    ShengPenKernelSysctlId id = SHENG_SYSCTL_NONE;
    int32_t clamped = 0;
    if (!sheng_pen_sysctl_validate(key, raw_val, &id, &clamped)) {
        return 0;
    }
    const char *canonical = sheng_pen_sysctl_canonical_name(id);
    if (!canonical) return 0;

    int n = snprintf(out_buf, out_cap, "%s=%d", canonical, (int)clamped);
    if (n <= 0 || (size_t)n >= out_cap) {
        out_buf[0] = '\0';
        return 0;
    }
    return 1;
}

// Build a minimal diff batch of strictly validated "<oid>=<int>" assignments
// for only the allowlisted OIDs that are available in the running kernel
// (bit set in current_valid_mask) AND whose target value differs from current.
static inline void sheng_pen_sysctl_build_diff_batch(const ShengPenKernelFeelConfig *target,
                                                     const ShengPenKernelFeelConfig *current,
                                                     uint8_t current_valid_mask,
                                                     ShengPenSysctlBatch *out_batch) {
    if (!out_batch) return;
    memset(out_batch, 0, sizeof(*out_batch));
    if (!target || !current || current_valid_mask == 0u) return;

    ShengPenKernelFeelConfig t = *target;
    sheng_pen_kernel_feel_sanitize(&t);

    if ((current_valid_mask & SHENG_PEN_SYSCTL_MASK_HOVER_MOVE) && current->hoverMove != t.hoverMove) {
        if (sheng_pen_sysctl_format_assignment("kern.unixnu_pen_hover_move", t.hoverMove,
                                               out_batch->assignments[out_batch->count],
                                               sizeof(out_batch->assignments[0]))) {
            out_batch->count++;
        }
    }
    if ((current_valid_mask & SHENG_PEN_SYSCTL_MASK_LIFT_DROP) && current->liftDrop != t.liftDrop) {
        if (sheng_pen_sysctl_format_assignment("kern.unixnu_pen_lift_drop", t.liftDrop,
                                               out_batch->assignments[out_batch->count],
                                               sizeof(out_batch->assignments[0]))) {
            out_batch->count++;
        }
    }
    if ((current_valid_mask & SHENG_PEN_SYSCTL_MASK_TAP_SLOP) && current->tapSlop != t.tapSlop) {
        if (sheng_pen_sysctl_format_assignment("kern.unixnu_pen_tap_slop", t.tapSlop,
                                               out_batch->assignments[out_batch->count],
                                               sizeof(out_batch->assignments[0]))) {
            out_batch->count++;
        }
    }
    if ((current_valid_mask & SHENG_PEN_SYSCTL_MASK_PMAX) && current->pmax != t.pmax) {
        if (sheng_pen_sysctl_format_assignment("kern.unixnu_pen_pmax", t.pmax,
                                               out_batch->assignments[out_batch->count],
                                               sizeof(out_batch->assignments[0]))) {
            out_batch->count++;
        }
    }
}

// Map live kern.unixnu_pen_pmax value to pressure sensitivity PopUp index:
//   0 = Soft (3000), 1 = Standard (4095), 2 = Firm (6000), 3 = High (8191)
static inline int sheng_pen_sysctl_pmax_to_preset_index(int32_t pmax) {
    if (pmax <= 3547) return 0;
    if (pmax <= 5047) return 1;
    if (pmax <= 7095) return 2;
    return 3;
}

static inline int32_t sheng_pen_sysctl_preset_index_to_pmax(int index) {
    if (index <= 0) return SHENG_PEN_SYSCTL_PMAX_SOFT;
    if (index == 1) return SHENG_PEN_SYSCTL_PMAX_STD;
    if (index == 2) return SHENG_PEN_SYSCTL_PMAX_FIRM;
    return SHENG_PEN_SYSCTL_PMAX_HIGH;
}

// ============================================================================
// Serialized Sysctl Diff Coalescer (M-2 Rapid Profile-Switch Convergence)
// ============================================================================

static inline void sheng_pen_sysctl_coalescer_init(ShengPenSysctlCoalescer *c) {
    if (!c) return;
    memset(c, 0, sizeof(*c));
}

// Record a new target profile kernel-feel request and return its monotonic
// generation token. Earlier queued tasks whose gen != latestGen skip execution
// so rapid profile cycling always converges to the final active profile.
static inline uint64_t sheng_pen_sysctl_coalescer_submit(ShengPenSysctlCoalescer *c,
                                                         const ShengPenKernelFeelConfig *target) {
    if (!c || !target) return 0ull;
    ShengPenKernelFeelConfig clean = *target;
    sheng_pen_kernel_feel_sanitize(&clean);
    c->latestGen++;
    c->latestTarget = clean;
    c->hasTarget = 1u;
    return c->latestGen;
}

// Evaluate a queued sysctl task on the serial worker queue using the freshly
// read post-write kernel state. Returns 1 if this task is still current (even
// if out_batch->count == 0 because kernel already matches), or 0 if superseded
// by a newer request (caller skips subprocesses and stale UI/HUD updates).
static inline int sheng_pen_sysctl_coalescer_prepare_batch(const ShengPenSysctlCoalescer *c,
                                                           uint64_t task_gen,
                                                           const ShengPenKernelFeelConfig *live_current,
                                                           uint8_t current_valid_mask,
                                                           ShengPenSysctlBatch *out_batch) {
    if (out_batch) memset(out_batch, 0, sizeof(*out_batch));
    if (!c || !c->hasTarget || task_gen == 0ull || task_gen != c->latestGen) {
        return 0;
    }
    sheng_pen_sysctl_build_diff_batch(&c->latestTarget, live_current, current_valid_mask, out_batch);
    return 1;
}

#ifdef __cplusplus
}
#endif

#endif // SHENG_PEN_SETTINGS_CORE_H
