// SPDX-License-Identifier: BSD-2-Clause-Patent
// Comprehensive host unit tests for ShengPenDockCore.h and
// ShengPenSettingsCore.h (v1.0.0: Profile store CRUD + v2->v3 migration,
// tolerant v3 JSON parsing, dynamic mouse/key tap classifier, unified 3-key
// short/long press state machine, discrete vs continuous long=NONE semantics,
// 80 ms HID key isolation, AXRole/Bundle smart scroll bypass, continuous
// scroll & momentum phase balance, button impulse & held glide with native
// momentum handoff, B2-2 stray-move guard, and allowlisted kernel sysctl diff
// batch builder).

#include <cassert>
#include <cmath>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <string>

#include "../src/ShengPenDockCore.h"
#include "../src/ShengPenLocalization.h"

static ShengPenDockSnapshot makeBaseSnap(uint64_t nowMs) {
    ShengPenDockSnapshot s;
    memset(&s, 0, sizeof(s));
    s.hall3 = 1u; // active-low: 1 = no magnet
    s.hall4 = 1u; // active-low: 1 = no magnet
    s.soc = -1;
    s.bleBattery = -1;
    s.btPoweredOn = 1u;
    s.nowMs = nowMs;
    return s;
}

static void test_mac_codec() {
    uint8_t msb[6] = {}, lsb[6] = {};
    assert(sheng_pen_dock_mac_from_words(SHENG_PEN_VALID_MAC_LOW, 0x11223344u, 0x00005566u, msb, lsb) == 0);
    assert(sheng_pen_dock_mac_from_words(SHENG_PEN_VALID_MAC_LOW | SHENG_PEN_VALID_MAC_HIGH, 0u, 0u, msb, lsb) == 0);
    assert(sheng_pen_dock_mac_from_words(SHENG_PEN_VALID_MAC_LOW | SHENG_PEN_VALID_MAC_HIGH,
                                         0xAABBCCDDu, 0x00001122u, msb, lsb) == 1);
    char mStr[18], lStr[18];
    sheng_pen_dock_format_mac(msb, mStr);
    sheng_pen_dock_format_mac(lsb, lStr);
    assert(strcmp(mStr, "11:22:AA:BB:CC:DD") == 0);
    assert(strcmp(lStr, "DD:CC:BB:AA:22:11") == 0);

    uint8_t parsed[6] = {};
    assert(sheng_pen_dock_parse_mac("  11-22-aa-bb-cc-dd \n", parsed) == 1);
    assert(memcmp(parsed, msb, 6u) == 0);
    assert(sheng_pen_dock_parse_mac("1:2:3:4:5:6", parsed) == 1);
    assert(parsed[0] == 1 && parsed[5] == 6);
    assert(sheng_pen_dock_parse_mac("11:22:33:44:55", parsed) == 0);
    assert(sheng_pen_dock_parse_mac("11:22:33:44:55:GG", parsed) == 0);
    assert(sheng_pen_dock_parse_mac("11:22:33:44:55:66:77", parsed) == 0);
    assert(sheng_pen_dock_parse_mac("", parsed) == 0);
    printf("[PASS] test_mac_codec\n");
}

static void test_kernel_diag_parser() {
    const char *sample =
        "[disp] ok=1\n"
        "[touch] st=4 fr=61323 err=0\n"
        "[pen] mode=4 init=0 m=1 cmd=0 svc=1 ev=3896 f1d=5636 dec=3869 rng=0 tip=0 "
        "xy=17570,11324 tilt=69,-18 palm=36 ble=1/1 r5=201 len=15 raw=1915 "
        "r2=17 r2len=2 key=0x4e p=1915 pmax=3096 dt=102ms\n";
    ShengPenKernelDiag d;
    assert(sheng_pen_dock_parse_kernel_diag(sample, &d) == 1);
    assert(d.present == 1u);
    assert(d.mode == 4u && d.initMode == 0u && d.model == 1u && d.cmdRc == 0);
    assert(d.svcActive == 1u && d.svcEvents == 3896u);
    assert(d.frames1d == 5636u && d.decoded == 3869u && d.palmDrops == 36u);
    assert(d.bleSeen == 1u && d.bleAttached == 1u);
    assert(d.r5Count == 201u && d.r2Count == 17u && d.lastKey == 0x4eu);
    assert(d.pressure == 1915u && d.pMax == 3096u && d.bleDtMs == 102u);

    const char *partial = "[pen] cmd=-110 pmax=4095 bogus=xyz ble=bad/token dt=ms mode=5\n";
    assert(sheng_pen_dock_parse_kernel_diag(partial, &d) == 1);
    assert(d.present == 1u && d.cmdRc == -110 && d.pMax == 4095u && d.mode == 5u);
    assert(d.bleSeen == 0u && d.bleAttached == 0u && d.bleDtMs == 0u);

    const char *p18 =
        "[pen] mode=4 init=0 m=1 cmd=0 svc=1 ev=999 f1d=1200 dec=990 rng=1 tip=1 "
        "xy=1000,2000 tilt=10,-5 palm=4 ble=1/1 r5=88 len=15 raw=1024 "
        "r2=12 r2len=2 key=0x4b p=1024 pmax=8191 dt=16ms str=2 r5hex=0500040000\n";
    assert(sheng_pen_dock_parse_kernel_diag(p18, &d) == 1);
    assert(d.present == 1u && d.mode == 4u && d.r5Count == 88u && d.r2Count == 12u);
    assert(d.lastKey == 0x4bu && d.pMax == 8191u && d.bleDtMs == 16u);

    assert(sheng_pen_dock_parse_kernel_diag("[touch] st=4\n", &d) == 0);
    assert(d.present == 0u);
    assert(sheng_pen_dock_parse_kernel_diag(nullptr, &d) == 0);
    printf("[PASS] test_kernel_diag_parser\n");
}

static void test_active_low_hall_hardware_states() {
    ShengPenDockStateMachine sm;
    sheng_pen_dock_sm_init(&sm);
    ShengPenDockViewState view;
    uint32_t notify = 0u;
    int autoPair = 0;

    ShengPenDockSnapshot s = makeBaseSnap(1000ull);
    s.dockFound = 1u;
    s.validMask = 0u;
    s.hall3 = 0u;
    s.hall4 = 0u;
    s.txState = 128u;
    s.voutMv = 4954u;
    s.ioutMa = 261u;
    s.placeErr = 2u;
    s.soc = 100;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 0u);
    assert(view.status == SHENG_PEN_UI_DISCONNECTED);
    assert(view.bestBattery == -1);

    s = makeBaseSnap(3000ull);
    s.dockFound = 1u;
    s.validMask = SHENG_PEN_VALID_HALL3 | SHENG_PEN_VALID_HALL4 | SHENG_PEN_VALID_SOC |
                  SHENG_PEN_VALID_TX_STATE | SHENG_PEN_VALID_TX_VOUT | SHENG_PEN_VALID_TX_IOUT |
                  SHENG_PEN_VALID_PLACE_ERROR;
    s.hall3 = 1u;
    s.hall4 = 0u;
    s.soc = 100;
    s.txState = 128u;
    s.placeErr = 0u;
    s.ioutMa = 261u;
    s.voutMv = 4954u;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 1u);
    assert(view.status == SHENG_PEN_UI_CHARGING);
    assert(view.bestBattery == 100 && view.batterySource == SHENG_PEN_BATT_SRC_DOCK);
    assert(view.powerMw == 1293u);
    assert((notify & SHENG_PEN_NOTIFY_CHARGING_STARTED) != 0u);

    s = makeBaseSnap(5000ull);
    s.dockFound = 1u;
    s.validMask = SHENG_PEN_VALID_HALL3 | SHENG_PEN_VALID_HALL4 | SHENG_PEN_VALID_PLACE_ERROR;
    s.hall3 = 0u;
    s.hall4 = 1u;
    s.placeErr = 2u;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 1u);
    assert(view.status == SHENG_PEN_UI_MISALIGNED);

    s = makeBaseSnap(7000ull);
    s.dockFound = 1u;
    s.validMask = SHENG_PEN_VALID_HALL3 | SHENG_PEN_VALID_HALL4 | SHENG_PEN_VALID_TX_STATE |
                  SHENG_PEN_VALID_TX_VOUT | SHENG_PEN_VALID_TX_IOUT | SHENG_PEN_VALID_PLACE_ERROR;
    s.hall3 = 1u;
    s.hall4 = 1u;
    s.soc = -1;
    s.bleConnected = 1u;
    s.bleBattery = 96;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 0u);
    assert(view.status == SHENG_PEN_UI_CONNECTED);
    assert(view.bestBattery == 96 && view.batterySource == SHENG_PEN_BATT_SRC_BLE);

    s.bleConnected = 0u;
    s.bleBattery = -1;
    s.nowMs = 9000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 0u);
    assert(view.status == SHENG_PEN_UI_DISCONNECTED);

    s.hall3 = 1u;
    s.hall4 = 0u;
    s.validMask |= SHENG_PEN_VALID_SOC;
    s.soc = 100;
    s.nowMs = 11000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 1u);
    assert(view.status == SHENG_PEN_UI_DOCKED_IDLE);
    assert(view.bestBattery == 100 && view.batterySource == SHENG_PEN_BATT_SRC_DOCK);

    printf("[PASS] test_active_low_hall_hardware_states\n");
}

static void test_status_priority_and_battery_resolver() {
    ShengPenDockStateMachine sm;
    sheng_pen_dock_sm_init(&sm);
    ShengPenDockViewState view;
    uint32_t notify = 0u;
    int autoPair = 0;

    ShengPenDockSnapshot s = makeBaseSnap(1000ull);
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.status == SHENG_PEN_UI_DISCONNECTED);
    assert(view.bestBattery == -1 && view.batterySource == SHENG_PEN_BATT_SRC_NONE);
    assert(view.pollIntervalMs == SHENG_PEN_POLL_IDLE_MS);
    assert(notify == SHENG_PEN_NOTIFY_NONE);

    s = makeBaseSnap(3000ull);
    s.dockFound = 1u;
    s.validMask = SHENG_PEN_VALID_HALL3 | SHENG_PEN_VALID_HALL4 | SHENG_PEN_VALID_SOC |
                  SHENG_PEN_VALID_TX_STATE | SHENG_PEN_VALID_TX_VOUT | SHENG_PEN_VALID_TX_IOUT |
                  SHENG_PEN_VALID_PLACE_ERROR;
    s.hall3 = 1u;
    s.hall4 = 0u;
    s.soc = 88;
    s.txState = 128u;
    s.voutMv = 4950u;
    s.ioutMa = 252u;
    s.placeErr = 0u;
    s.bleConnected = 1u;
    s.bleBattery = 85;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.status == SHENG_PEN_UI_CHARGING);
    assert(view.bestBattery == 88 && view.batterySource == SHENG_PEN_BATT_SRC_DOCK);
    assert(view.powerMw == 1247u);
    assert(view.pollIntervalMs == SHENG_PEN_POLL_ACTIVE_MS);
    assert(notify == SHENG_PEN_NOTIFY_CHARGING_STARTED);

    s.hall3 = 0u;
    s.hall4 = 1u;
    s.placeErr = 2u;
    s.nowMs = 5000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.status == SHENG_PEN_UI_MISALIGNED);
    assert((notify & SHENG_PEN_NOTIFY_MISALIGNED) == 0u);

    s.nowMs = 7000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_MISALIGNED) != 0u);
    s.nowMs = 9000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_MISALIGNED) == 0u);

    s.hall3 = 1u;
    s.hall4 = 0u;
    s.placeErr = 0u;
    s.txState = 0u;
    s.voutMv = 0u;
    s.ioutMa = 0u;
    s.soc = 100;
    s.nowMs = 11000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.status == SHENG_PEN_UI_DOCKED_IDLE);
    assert(view.bestBattery == 100 && view.batterySource == SHENG_PEN_BATT_SRC_DOCK);

    s.hall3 = 1u;
    s.hall4 = 1u;
    s.bleConnected = 1u;
    s.bleBattery = -1;
    s.nowMs = 15000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 0u);
    assert(view.status == SHENG_PEN_UI_CONNECTED);
    assert(view.bestBattery == 100 && view.batterySource == SHENG_PEN_BATT_SRC_CACHED);

    s.nowMs = 11000ull + SHENG_PEN_CACHE_MAX_AGE_MS + 1ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.bestBattery == -1 && view.batterySource == SHENG_PEN_BATT_SRC_NONE);

    printf("[PASS] test_status_priority_and_battery_resolver\n");
}

static void test_auto_pair_debounce_and_backoff() {
    ShengPenDockStateMachine sm;
    sheng_pen_dock_sm_init(&sm);
    ShengPenDockViewState view;
    uint32_t notify = 0u;
    int autoPair = 0;

    ShengPenDockSnapshot s = makeBaseSnap(1000ull);
    s.dockFound = 1u;
    s.validMask = SHENG_PEN_VALID_HALL3 | SHENG_PEN_VALID_HALL4 |
                  SHENG_PEN_VALID_MAC_LOW | SHENG_PEN_VALID_MAC_HIGH |
                  SHENG_PEN_VALID_PLACE_ERROR;
    s.hall3 = 1u;
    s.hall4 = 0u;
    s.macValid = 1u;
    s.bleConnected = 0u;

    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 1u && autoPair == 0);
    s.nowMs = 2000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);
    s.nowMs = 2500ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 1);

    sheng_pen_dock_record_pair_result(&sm, 0, 5000ull);
    s.nowMs = 14999ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);
    s.nowMs = 15000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 1);

    sheng_pen_dock_record_pair_result(&sm, 0, 20000ull);
    s.nowMs = 49999ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);
    s.nowMs = 50000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 1);

    sheng_pen_dock_record_pair_result(&sm, 0, 55000ull);
    s.nowMs = 114999ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);
    s.nowMs = 115000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 1);

    sheng_pen_dock_record_pair_result(&sm, 0, 120000ull);
    assert(sm.autoPairExhausted == 1u);
    s.nowMs = 999999ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);

    s.hall3 = 1u;
    s.hall4 = 1u;
    s.nowMs = 1002000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(view.dockPresent == 0u && sm.autoPairExhausted == 0u && sm.consecutiveFailures == 0u);

    s.hall4 = 0u;
    s.nowMs = 1005000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 0);
    s.nowMs = 1006500ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(autoPair == 1);

    s.hall4 = 1u;
    s.bleConnected = 1u;
    s.bleBattery = 75;
    s.nowMs = 1009000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_PAIRED_CONNECTED) != 0u);
    s.nowMs = 1011000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_PAIRED_CONNECTED) == 0u);

    printf("[PASS] test_auto_pair_debounce_and_backoff\n");
}

static void test_low_battery_hysteresis() {
    ShengPenDockStateMachine sm;
    sheng_pen_dock_sm_init(&sm);
    ShengPenDockViewState view;
    uint32_t notify = 0u;
    int autoPair = 0;

    ShengPenDockSnapshot s = makeBaseSnap(1000ull);
    s.bleConnected = 1u;
    s.bleBattery = 30;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert(notify == SHENG_PEN_NOTIFY_NONE);

    s.bleBattery = 20;
    s.nowMs = 3000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) != 0u);

    s.bleBattery = 18; s.nowMs = 5000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) == 0u);
    s.bleBattery = 24; s.nowMs = 7000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) == 0u);
    s.bleBattery = 19; s.nowMs = 9000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) == 0u);

    s.bleBattery = 26; s.nowMs = 11000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) == 0u);
    s.bleBattery = 20; s.nowMs = 13000ull;
    sheng_pen_dock_step(&sm, &s, &view, &notify, &autoPair);
    assert((notify & SHENG_PEN_NOTIFY_LOW_BATTERY) != 0u);

    printf("[PASS] test_low_battery_hysteresis\n");
}

// ============================================================================
// v3.0.0 Profile Store CRUD, Built-in Protection & v2->v3 Migration Tests
// ============================================================================

static void test_v3_profile_store_crud_and_limits() {
    ShengPenProfileStore store;
    sheng_pen_store_init_default(&store);

    // 1. Default factory store: 2 built-in profiles, tablet active
    assert(store.version == SHENG_PEN_STORE_VERSION);
    assert(store.count == 2u);
    assert(strcmp(store.activeProfileId, "tablet") == 0);

    const ShengPenProfile *tab = &store.profiles[0];
    assert(strcmp(tab->id, "tablet") == 0 && tab->builtin == 1u);
    assert(tab->longPressMs == 420u);
    assert(tab->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_SCROLL_DOWN);
    assert(tab->keys[SHENG_PEN_KEY_LOWER].longAction  == SHENG_ACT_NONE);
    assert(tab->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_SCROLL_UP);
    assert(tab->keys[SHENG_PEN_KEY_UPPER].longAction  == SHENG_ACT_NONE);
    assert(tab->keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SWITCH_PROFILE_NEXT);
    assert(tab->keys[SHENG_PEN_KEY_FOCUS].longAction  == SHENG_ACT_SCREENSHOT);
    assert(tab->scrollMode == SHENG_PEN_SCROLL_TOUCH_DRAG);
    assert(tab->dragThresholdPx == 10.0 && tab->scrollSpeed == 1.2);
    assert(tab->naturalScroll == 1u && tab->momentumEnabled == 1u);
    assert(tab->kernelFeel.syncEnabled == 1u && tab->kernelFeel.hoverMove == 0);
    assert(tab->kernelFeel.liftDrop == 55 && tab->kernelFeel.tapSlop == 90 && tab->kernelFeel.pmax == 4095);

    const ShengPenProfile *drw = &store.profiles[1];
    assert(strcmp(drw->id, "drawing") == 0 && drw->builtin == 1u);
    assert(drw->longPressMs == 420u);
    assert(drw->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_UNDO);
    assert(drw->keys[SHENG_PEN_KEY_LOWER].longAction  == SHENG_ACT_NONE);
    assert(drw->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_REDO);
    assert(drw->keys[SHENG_PEN_KEY_UPPER].longAction  == SHENG_ACT_NONE);
    assert(drw->keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SWITCH_PROFILE_NEXT);
    assert(drw->keys[SHENG_PEN_KEY_FOCUS].longAction  == SHENG_ACT_SCREENSHOT);
    assert(drw->scrollMode == SHENG_PEN_SCROLL_OFF);
    assert(drw->kernelFeel.syncEnabled == 1u && drw->kernelFeel.hoverMove == 1);
    assert(drw->kernelFeel.liftDrop == 55 && drw->kernelFeel.tapSlop == 40 && drw->kernelFeel.pmax == 4095);

    // 2. Built-in protection: cannot delete or rename tablet/drawing
    assert(sheng_pen_store_delete(&store, "tablet") == 0);
    assert(sheng_pen_store_delete(&store, "drawing") == 0);
    assert(sheng_pen_store_rename(&store, "tablet", "Hacked") == 0);
    assert(sheng_pen_store_rename(&store, "drawing", "Hacked") == 0);
    assert(store.count == 2u);

    // 3. Built-in profiles ARE editable and one-click resettable
    store.profiles[0].longPressMs = 600u;
    store.profiles[0].keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_COPY;
    store.profiles[0].kernelFeel.hoverMove = 1;
    assert(sheng_pen_store_reset_builtin(&store, "tablet") == 1);
    assert(store.profiles[0].longPressMs == 420u);
    assert(store.profiles[0].keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_SCROLL_DOWN);
    assert(store.profiles[0].kernelFeel.hoverMove == 0);

    // 4. Add custom profiles up to 12 cap (10 custom + 2 builtin = 12)
    char customIds[12][SHENG_PEN_PROFILE_ID_CAP];
    for (int i = 0; i < 10; ++i) {
        int idx = sheng_pen_store_add_custom(&store, "drawing", nullptr, customIds[i], sizeof(customIds[i]));
        assert(idx == i + 2);
        assert(store.profiles[idx].builtin == 0u);
        assert(store.profiles[idx].scrollMode == SHENG_PEN_SCROLL_OFF); // cloned from drawing
        assert(store.profiles[idx].keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_UNDO);
    }
    assert(store.count == SHENG_PEN_MAX_PROFILES);
    // 13th profile rejected cleanly
    char overflowId[SHENG_PEN_PROFILE_ID_CAP];
    assert(sheng_pen_store_add_custom(&store, "tablet", nullptr, overflowId, sizeof(overflowId)) == -1);
    assert(store.count == SHENG_PEN_MAX_PROFILES);

    // 5. Rename custom profile (trims whitespace; rejects blank)
    assert(sheng_pen_store_rename(&store, customIds[0], "   ") == 0);
    assert(sheng_pen_store_rename(&store, customIds[0], "  PDF 阅读  ") == 1);
    assert(strcmp(store.profiles[2].name, "PDF 阅读") == 0);
    assert(sheng_pen_store_reset_builtin(&store, customIds[0]) == 0);

    // 6. Target-profile reference cleanup & active fallback on delete
    store.profiles[0].keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_SWITCH_PROFILE_TARGET;
    sheng_pen_copy_str(store.profiles[0].keys[SHENG_PEN_KEY_FOCUS].shortTargetProfileId,
                       sizeof(store.profiles[0].keys[SHENG_PEN_KEY_FOCUS].shortTargetProfileId),
                       customIds[0]);
    assert(sheng_pen_store_set_active(&store, customIds[0]) == 1);
    assert(strcmp(store.activeProfileId, customIds[0]) == 0);
    // Delete the active custom profile -> falls back to tablet & clears dangling target ref!
    assert(sheng_pen_store_delete(&store, customIds[0]) == 1);
    assert(store.count == SHENG_PEN_MAX_PROFILES - 1u);
    assert(strcmp(store.activeProfileId, "tablet") == 0);
    assert(store.profiles[0].keys[SHENG_PEN_KEY_FOCUS].shortTargetProfileId[0] == '\0');

    // 7. Cycle next wraps cleanly across all profiles
    assert(sheng_pen_store_set_active(&store, "tablet") == 1);
    const ShengPenProfile *next1 = sheng_pen_store_cycle_next(&store);
    assert(next1 && strcmp(next1->id, "drawing") == 0);
    for (uint32_t step = 0u; step < store.count - 1u; ++step) {
        sheng_pen_store_cycle_next(&store);
    }
    assert(strcmp(store.activeProfileId, "tablet") == 0);

    // 8. Sanitize recovers corrupted/missing built-in profiles and bad activeId
    ShengPenProfileStore broken;
    memset(&broken, 0, sizeof(broken));
    broken.count = 0u;
    sheng_pen_copy_str(broken.activeProfileId, sizeof(broken.activeProfileId), "nonexistent");
    sheng_pen_store_sanitize(&broken);
    assert(broken.count == 2u);
    assert(sheng_pen_store_find_index(&broken, "tablet") >= 0);
    assert(sheng_pen_store_find_index(&broken, "drawing") >= 0);
    assert(strcmp(broken.activeProfileId, "tablet") == 0);

    // 9. needs_event_tap reflects active profile bindings and scrollMode (zero-overhead standby)
    assert(sheng_pen_store_needs_event_tap(&broken) == 1);
    // Clear all keys and scroll on active profile -> zero-overhead standby!
    ShengPenProfile *act = sheng_pen_store_active_profile_mut(&broken);
    act->scrollMode = SHENG_PEN_SCROLL_OFF;
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        act->keys[s].shortAction = SHENG_ACT_NONE;
        act->keys[s].longAction  = SHENG_ACT_NONE;
    }
    assert(sheng_pen_store_needs_event_tap(&broken) == 0);
    // Re-binding a single key action requires key tap again
    act->keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_SWITCH_PROFILE_NEXT;
    assert(sheng_pen_store_needs_event_tap(&broken) == 1);

    printf("[PASS] test_v3_profile_store_crud_and_limits\n");
}

static void test_v3_profile_v2_migration() {
    ShengPenProfileStore store;
    ShengPenLegacyV2Config v2;

    // 1. Migrating v2 Drawing user -> activates built-in drawing, preserves bypass bundles
    memset(&v2, 0, sizeof(v2));
    v2.scrollMode = (int)SHENG_PEN_SCROLL_OFF;
    v2.naturalScroll = 1;
    v2.inertiaEnabled = 1;
    v2.scrollSensitivity = 1.4;
    v2.dragThresholdPx = 12.0;
    v2.lowerKeyAction = (int)SHENG_V2_BTN_UNDO;
    v2.upperKeyAction = (int)SHENG_V2_BTN_REDO;
    v2.focusKeyAction = (int)SHENG_V2_BTN_FOCUS_SMART;
    sheng_pen_copy_str(v2.bypassBundles, sizeof(v2.bypassBundles), "com.custom.Paint");
    sheng_pen_store_migrate_from_v2(&store, &v2);
    assert(strcmp(store.activeProfileId, "drawing") == 0);
    const ShengPenProfile *active = sheng_pen_store_active_profile(&store);
    assert(active->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_UNDO);
    assert(active->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_REDO);
    assert(active->keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SWITCH_PROFILE_NEXT);
    assert(active->keys[SHENG_PEN_KEY_FOCUS].longAction  == SHENG_ACT_SCREENSHOT);
    assert(strcmp(active->bypassBundles, "com.custom.Paint") == 0);

    // 2. Migrating v2 Tablet user -> activates built-in tablet with custom speed/threshold
    memset(&v2, 0, sizeof(v2));
    v2.scrollMode = (int)SHENG_PEN_SCROLL_TOUCH_DRAG;
    v2.naturalScroll = 0;
    v2.inertiaEnabled = 1;
    v2.scrollSensitivity = 1.8;
    v2.dragThresholdPx = 14.0;
    v2.lowerKeyAction = (int)SHENG_V2_BTN_SCROLL_DOWN;
    v2.upperKeyAction = (int)SHENG_V2_BTN_SCROLL_UP;
    v2.focusKeyAction = (int)SHENG_V2_BTN_FOCUS_SMART;
    sheng_pen_store_migrate_from_v2(&store, &v2);
    assert(strcmp(store.activeProfileId, "tablet") == 0);
    active = sheng_pen_store_active_profile(&store);
    assert(active->naturalScroll == 0u && active->scrollSpeed == 1.8 && active->dragThresholdPx == 14.0);
    assert(active->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_SCROLL_DOWN);
    assert(active->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_SCROLL_UP);

    // 3. Migrating bespoke v2 Hold-Button user -> preserves into custom profile & activates it
    memset(&v2, 0, sizeof(v2));
    v2.scrollMode = (int)SHENG_PEN_SCROLL_HOLD_BUTTON;
    v2.naturalScroll = 1;
    v2.inertiaEnabled = 0;
    v2.scrollSensitivity = 1.5;
    v2.dragThresholdPx = 8.0;
    v2.lowerKeyAction = (int)SHENG_V2_BTN_HOLD_SCROLL;
    v2.upperKeyAction = (int)SHENG_V2_BTN_RIGHT_CLICK;
    v2.focusKeyAction = (int)SHENG_V2_BTN_SCREENSHOT;
    sheng_pen_store_migrate_from_v2(&store, &v2);
    assert(store.count == 3u);
    assert(strcmp(store.activeProfileId, "custom_1") == 0);
    active = sheng_pen_store_active_profile(&store);
    assert(active->builtin == 0u);
    assert(active->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON);
    assert(active->keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_HOLD_SCROLL);
    assert(active->keys[SHENG_PEN_KEY_UPPER].shortAction == SHENG_ACT_RIGHT_CLICK);
    assert(active->keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SCREENSHOT);

    printf("[PASS] test_v3_profile_v2_migration\n");
}

// ============================================================================
// v3.0.0 Unified 3-Button Short/Long Press State Machine Tests
// ============================================================================

static void test_v3_unified_3key_short_long_press() {
    ShengPenProfile p;
    sheng_pen_profile_init_tablet(&p);
    ShengPenKeyEngine ke;
    sheng_pen_key_engine_init(&ke);
    ShengPenKeyEngineOutput out;

    // 1. Zero-latency 0 ms continuous scroll when longAction == NONE (tablet Lower = SCROLL_DOWN)
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_LOWER, 0, 1000ull, &out);
    assert(out.startTimer == 0u);
    assert(out.cmd == SHENG_KEY_CMD_START_GLIDE_HOLD && out.action == SHENG_ACT_SCROLL_DOWN);
    // Auto-repeat while held -> no duplicate command
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_LOWER, 1, 1300ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE && out.startTimer == 0u);
    // KeyUp -> smoothly stops continuous glide, does NOT double fire
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_LOWER, 1800ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_STOP_GLIDE_HOLD && out.action == SHENG_ACT_SCROLL_DOWN);
    assert(out.cancelTimer == 0u && ke.slots[SHENG_PEN_KEY_LOWER].active == 0u);

    // 2. Discrete action when longAction == NONE (drawing Lower = UNDO):
    //    arms timer on KeyDown; quick tap (< longPressMs) fires UNDO on KeyUp;
    //    holding >= longPressMs silently does nothing!
    ShengPenProfile drw;
    sheng_pen_profile_init_drawing(&drw);
    sheng_pen_key_engine_on_down(&ke, &drw, SHENG_PEN_KEY_LOWER, 0, 2000ull, &out);
    assert(out.startTimer == 1u && out.timerDelayMs == 420u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_LOWER].active == 1u);
    sheng_pen_key_engine_on_up(&ke, &drw, SHENG_PEN_KEY_LOWER, 2100ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && out.action == SHENG_ACT_UNDO);
    assert(ke.slots[SHENG_PEN_KEY_LOWER].active == 0u);

    // 3. Long press armed (tablet Focus: Short = SWITCH_PROFILE_NEXT, Long = SCREENSHOT, 420 ms)
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 3000ull, &out);
    assert(out.startTimer == 1u && out.timerDelayMs == 420u && out.cmd == SHENG_KEY_CMD_NONE);
    const uint64_t g1 = out.timerGeneration;
    // Release at 3419 ms (419 ms < 420 ms) -> Short press fires SWITCH_PROFILE_NEXT
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 3419ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE);
    assert(out.action == SHENG_ACT_SWITCH_PROFILE_NEXT);
    // Late stale timer MUST NOT fire!
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_FOCUS, g1, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE);

    // 4. Long press fires on timer at 420 ms; release does NOT trigger short action!
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 4000ull, &out);
    assert(out.startTimer == 1u);
    const uint64_t g2 = out.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_FOCUS, g2, &out);
    assert(out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && out.action == SHENG_ACT_SCREENSHOT);
    // Duplicate timer ignored
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_FOCUS, g2, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE);
    // KeyUp after longFired -> clears cleanly with NO short action
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 4700ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_NONE);

    // 5. Short=SCROLL_DOWN while Long=COPY -> short release fires IMPULSE (never sticks held!)
    p.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_SCROLL_DOWN;
    p.keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_COPY;
    p.longPressMs = 500u;
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_LOWER, 0, 5000ull, &out);
    assert(out.startTimer == 1u && out.timerDelayMs == 500u && out.cmd == SHENG_KEY_CMD_NONE);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_LOWER, 5150ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_FIRE_GLIDE_IMPULSE);
    assert(out.action == SHENG_ACT_SCROLL_DOWN);

    // 6. Long=SCROLL_UP while Short=PASTE -> timer starts continuous glide, KeyUp stops it!
    p.keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_PASTE;
    p.keys[SHENG_PEN_KEY_UPPER].longAction  = SHENG_ACT_SCROLL_UP;
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_UPPER, 0, 6000ull, &out);
    assert(out.startTimer == 1u);
    const uint64_t g3 = out.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_UPPER, g3, &out);
    assert(out.cmd == SHENG_KEY_CMD_START_GLIDE_HOLD && out.action == SHENG_ACT_SCROLL_UP);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_UPPER, 6900ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_STOP_GLIDE_HOLD && out.action == SHENG_ACT_SCROLL_UP);

    // 7. SWITCH_PROFILE_TARGET preserves exact targetProfileId on both short and long slots
    p.keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_SWITCH_PROFILE_TARGET;
    sheng_pen_copy_str(p.keys[SHENG_PEN_KEY_UPPER].shortTargetProfileId,
                       sizeof(p.keys[SHENG_PEN_KEY_UPPER].shortTargetProfileId), "drawing");
    p.keys[SHENG_PEN_KEY_UPPER].longAction = SHENG_ACT_SWITCH_PROFILE_TARGET;
    sheng_pen_copy_str(p.keys[SHENG_PEN_KEY_UPPER].longTargetProfileId,
                       sizeof(p.keys[SHENG_PEN_KEY_UPPER].longTargetProfileId), "custom_3");
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_UPPER, 0, 7000ull, &out);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_UPPER, 7100ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && out.action == SHENG_ACT_SWITCH_PROFILE_TARGET);
    assert(strcmp(out.targetProfileId, "drawing") == 0);
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_UPPER, 0, 8000ull, &out);
    const uint64_t g4 = out.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_UPPER, g4, &out);
    assert(out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && out.action == SHENG_ACT_SWITCH_PROFILE_TARGET);
    assert(strcmp(out.targetProfileId, "custom_3") == 0);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_UPPER, 8600ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE);

    // 8. HOLD_SCROLL on Long press + reset_all on tap-disable / profile switch
    p.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_ESCAPE;
    p.keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_HOLD_SCROLL;
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_LOWER, 0, 9000ull, &out);
    assert(sheng_pen_key_engine_is_hold_scroll_active(&ke) == 0);
    const uint64_t g5 = out.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_LOWER, g5, &out);
    assert(out.cmd == SHENG_KEY_CMD_START_HOLD_SCROLL);
    assert(sheng_pen_key_engine_is_hold_scroll_active(&ke) == 1);

    uint8_t cancelTimers = 0u, stopGlide = 0u, stopHold = 0u;
    sheng_pen_key_engine_reset_all(&ke, &cancelTimers, &stopGlide, &stopHold);
    assert(cancelTimers == 1u && stopHold == 1u && sheng_pen_key_engine_is_hold_scroll_active(&ke) == 0);

    printf("[PASS] test_v3_unified_3key_short_long_press\n");
}

// ============================================================================
// Key Correlator & Keyboard Isolation (B2-1, B2-3)
// ============================================================================

static void test_settings_key_correlator_and_keyboard_isolation() {
    assert(sheng_pen_key_slot_from_hid_usage(0x4Eu) == SHENG_PEN_KEY_LOWER);
    assert(sheng_pen_key_slot_from_hid_usage(0x4Bu) == SHENG_PEN_KEY_UPPER);
    assert(sheng_pen_key_slot_from_hid_usage(0x6Eu) == SHENG_PEN_KEY_FOCUS);
    assert(sheng_pen_key_slot_from_hid_usage(0x04u) == SHENG_PEN_KEY_NONE);
    assert(sheng_pen_key_slot_from_vk(121) == SHENG_PEN_KEY_LOWER);
    assert(sheng_pen_key_slot_from_vk(116) == SHENG_PEN_KEY_UPPER);
    assert(sheng_pen_key_slot_from_vk(80) == SHENG_PEN_KEY_FOCUS);
    assert(sheng_pen_key_slot_from_vk(0) == SHENG_PEN_KEY_NONE);

    ShengPenKeyCorrelator corr;
    sheng_pen_key_correlator_init(&corr);

    // Main Xiaomi Magnetic Keyboard PageDown -> NO Focus Pen HID report -> MUST NOT match
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 1000ull) == 0);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 1050ull) == 0);

    // Focus Pen HID 0x4E down + CG KeyDown within 80 ms -> matches!
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_LOWER, 1, 2000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 2035ull) == 1);
    // Double-claim rejected
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 2040ull) == 0);
    // Auto-repeat matched
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 1, 2400ull) == 1);
    // Paired KeyUp matched & cleared
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_LOWER, 0, 2600ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 2610ull) == 1);

    // Stale > 80 ms rejected; exact 80 ms boundary accepted
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_UPPER, 1, 5000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_UPPER, 1, 0, 5081ull) == 0);
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_FOCUS, 1, 6000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_FOCUS, 1, 0, 6080ull) == 1);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_FOCUS, 0, 0, 6150ull) == 1);

    // Regression B2-3: unpaired KeyUp MUST NOT be swallowed when cgInterceptedActive == 0
    sheng_pen_key_correlator_init(&corr);
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_LOWER, 0, 7000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 7010ull) == 0);
    assert(corr.hasHidUp[SHENG_PEN_KEY_LOWER] == 0u);

    printf("[PASS] test_settings_key_correlator_and_keyboard_isolation\n");
}

// ============================================================================
// Scroll Bypass, Tap-vs-Drag, Inertia, Sliding-Window Velocity & Button Glide
// ============================================================================

static void test_settings_drag_bypass_classifier() {
    ShengPenProfile p;
    sheng_pen_profile_init_drawing(&p); // scrollMode == OFF

    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXWebArea", 0) == SHENG_DRAG_PASSTHROUGH);

    p.scrollMode = SHENG_PEN_SCROLL_HOLD_BUTTON;
    p.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_HOLD_SCROLL;
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXWebArea", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 1, 0, "org.kde.krita", "AXGroup", 0) == SHENG_DRAG_HOLD_SCROLL);

    sheng_pen_profile_init_tablet(&p); // scrollMode == TOUCH_DRAG
    assert(sheng_pen_should_intercept_drag(&p, 0, 0, 0, "com.apple.Safari", "AXWebArea", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 1, "com.apple.Safari", "AXWebArea", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.freeform", "AXScrollArea", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "COM.APPLE.PREVIEW", "AXGroup", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "org.kde.krita", "AXUnknown", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXSlider", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXTitleBar", 0) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXTextArea", 1) == SHENG_DRAG_PASSTHROUGH);
    assert(sheng_pen_should_intercept_drag(&p, 1, 0, 0, "com.apple.Safari", "AXWebArea", 0) == SHENG_DRAG_SMART_SCROLL);

    printf("[PASS] test_settings_drag_bypass_classifier\n");
}

static void test_settings_scroll_tap_vs_drag_and_direction() {
    ShengPenProfile p;
    sheng_pen_profile_init_tablet(&p);
    p.naturalScroll = 1u;
    p.momentumEnabled = 0u;
    p.scrollSpeed = 1.2;
    p.dragThresholdPx = 6.0;

    ShengPenScrollEngine eng;
    sheng_pen_scroll_engine_init(&eng);
    ShengPenScrollOutput out;

    sheng_pen_scroll_on_down(&eng, &p, 300.0, 400.0, 1000ull, SHENG_DRAG_SMART_SCROLL, &out);
    assert(out.consumeEvent == 1u && eng.state == SHENG_SCROLL_STATE_PENDING);
    sheng_pen_scroll_on_move(&eng, &p, 303.0, 404.0, 1016ull, 1, 0, &out);
    assert(eng.state == SHENG_SCROLL_STATE_PENDING && out.emitScroll == 0u);
    sheng_pen_scroll_on_up(&eng, &p, 1040ull, &out);
    assert(out.emitClick == 1u && out.clickX == 300.0 && out.clickY == 400.0 && eng.state == SHENG_SCROLL_STATE_IDLE);

    sheng_pen_scroll_on_down(&eng, &p, 300.0, 400.0, 2000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 380.0, 2016ull, 1, 0, &out);
    assert(eng.state == SHENG_SCROLL_STATE_SCROLLING && out.emitScroll == 1u && out.scrollDy == -24);
    sheng_pen_scroll_on_up(&eng, &p, 2032ull, &out);
    assert(out.emitClick == 0u && out.startInertiaTimer == 0u && eng.state == SHENG_SCROLL_STATE_IDLE);

    p.naturalScroll = 0u;
    sheng_pen_scroll_on_down(&eng, &p, 300.0, 400.0, 3000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 380.0, 3016ull, 1, 0, &out);
    assert(out.emitScroll == 1u && out.scrollDy == 24);
    sheng_pen_scroll_on_up(&eng, &p, 3032ull, &out);
    assert(eng.state == SHENG_SCROLL_STATE_IDLE);

    printf("[PASS] test_settings_scroll_tap_vs_drag_and_direction\n");
}

static void test_scroll_phases_inertia_b22_and_velocity() {
    ShengPenProfile p;
    sheng_pen_profile_init_tablet(&p);
    p.naturalScroll = 1u;
    p.momentumEnabled = 1u;
    p.scrollSpeed = 1.0;
    p.dragThresholdPx = 10.0;

    ShengPenScrollEngine eng;
    sheng_pen_scroll_engine_init(&eng);
    ShengPenScrollOutput out;

    // 1. Full balanced phase lifecycle: BEGAN -> CHANGED -> ENDED -> MOMENTUM_BEGIN -> CONTINUE -> END
    sheng_pen_scroll_on_down(&eng, &p, 200.0, 500.0, 1000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 200.0, 488.0, 1010ull, 1, 0, &out);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN && out.scrollDy == -12);
    sheng_pen_scroll_on_move(&eng, &p, 200.0, 473.0, 1020ull, 1, 0, &out);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_CHANGED && out.scrollDy == -15);
    sheng_pen_scroll_on_up(&eng, &p, 1024ull, &out);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED && out.scrollDy == 0);
    assert(out.startInertiaTimer == 1u && eng.state == SHENG_SCROLL_STATE_INERTIA);

    uint64_t t = 1032ull;
    sheng_pen_scroll_on_inertia_tick(&eng, t, &out);
    assert(out.momentumPhase == SHENG_MOMENTUM_BEGIN && out.scrollDy < 0);
    t += 8ull;
    sheng_pen_scroll_on_inertia_tick(&eng, t, &out);
    assert(out.momentumPhase == SHENG_MOMENTUM_CONTINUE && out.scrollDy < 0);

    int gotEnd = 0;
    for (int i = 0; i < 600 && eng.state == SHENG_SCROLL_STATE_INERTIA; ++i) {
        t += 8ull;
        sheng_pen_scroll_on_inertia_tick(&eng, t, &out);
        if (out.momentumPhase == SHENG_MOMENTUM_END) {
            assert(out.emitScroll == 1u && out.scrollDy == 0 && out.stopInertiaTimer == 1u);
            gotEnd = 1;
        }
    }
    assert(gotEnd == 1 && eng.state == SHENG_SCROLL_STATE_IDLE);

    // 2. Regression B2-2: missed LeftMouseUp self-heals cleanly with balanced ENDED (0)
    sheng_pen_scroll_on_down(&eng, &p, 300.0, 300.0, 5000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 280.0, 5016ull, 1, 0, &out);
    assert(out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN && eng.scrollPhaseOpen == 1u);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 240.0, 5032ull, 0, 0, &out);
    assert(eng.state == SHENG_SCROLL_STATE_IDLE && eng.scrollPhaseOpen == 0u);
    assert(out.emitScroll == 1u && out.scrollDx == 0 && out.scrollDy == 0 && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED);

    // 3. Sliding-window velocity prevents paired 2ms/6ms burst spikes
    sheng_pen_scroll_engine_init(&eng);
    sheng_pen_scroll_on_down(&eng, &p, 300.0, 500.0, 10000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 488.0, 10010ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 488.0, 10016ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 480.0, 10018ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 480.0, 10024ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 472.0, 10026ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 472.0, 10032ull, 1, 0, &out);
    sheng_pen_scroll_on_move(&eng, &p, 300.0, 464.0, 10034ull, 1, 0, &out);
    sheng_pen_scroll_on_up(&eng, &p, 10036ull, &out);
    assert(eng.state == SHENG_SCROLL_STATE_INERTIA && eng.velY < -700.0 && eng.velY > -1500.0);

    // 4. Proximity leave during INERTIA preserves coasting, during SCROLLING closes with ENDED (0)
    sheng_pen_scroll_on_proximity_leave(&eng, 10040ull, &out);
    assert(eng.state == SHENG_SCROLL_STATE_INERTIA && out.stopInertiaTimer == 0u);
    sheng_pen_scroll_cancel_inertia(&eng, &out);
    assert(eng.state == SHENG_SCROLL_STATE_IDLE);

    sheng_pen_scroll_on_down(&eng, &p, 200.0, 500.0, 12000ull, SHENG_DRAG_SMART_SCROLL, &out);
    sheng_pen_scroll_on_move(&eng, &p, 200.0, 480.0, 12016ull, 1, 0, &out);
    assert(eng.scrollPhaseOpen == 1u);
    sheng_pen_scroll_on_proximity_leave(&eng, 12024ull, &out);
    assert(eng.state == SHENG_SCROLL_STATE_IDLE && eng.scrollPhaseOpen == 0u);
    assert(out.emitClick == 0u && out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED);

    // 5. Refractory window elevates threshold to 16pt for 140ms after scroll end
    sheng_pen_scroll_on_down(&eng, &p, 200.0, 480.0, 12100ull, SHENG_DRAG_SMART_SCROLL, &out);
    assert(eng.activeDragThresholdPx == SHENG_PEN_REFRACTORY_MIN_THRESH_PX);
    sheng_pen_scroll_on_move(&eng, &p, 200.0, 468.0, 12116ull, 1, 0, &out);
    assert(eng.state == SHENG_SCROLL_STATE_PENDING && out.emitScroll == 0u);
    sheng_pen_scroll_on_up(&eng, &p, 12124ull, &out);
    assert(out.emitClick == 1u);

    // 6. Double-click tracker
    ShengPenClickTracker ct;
    sheng_pen_click_tracker_init(&ct);
    assert(sheng_pen_click_tracker_next(&ct, 100.0, 200.0, 1000ull) == 1);
    assert(sheng_pen_click_tracker_next(&ct, 103.0, 204.0, 1300ull) == 2);
    assert(sheng_pen_click_tracker_next(&ct, 103.0, 204.0, 1500ull) == 3);
    assert(sheng_pen_click_tracker_next(&ct, 103.0, 204.0, 1700ull) == 1);
    assert(sheng_pen_click_tracker_next(&ct, 103.0, 204.0, 2200ull) == 1);

    printf("[PASS] test_scroll_phases_inertia_b22_and_velocity\n");
}

static void test_v3_button_scroll_glide_impulse_and_hold() {
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenButtonGlideOutput out;

    // 1. One-shot IMPULSE (SCROLL_DOWN): exact -360 pt, balanced BEGAN -> CHANGED+ -> ENDED (0)
    sheng_pen_btn_glide_start_impulse(&g, 1, 1000ull, &out);
    assert(out.startTimer == 1u && g.active == 1u);
    int began = 0, changed = 0, ended = 0;
    int32_t totalDy = 0;
    uint64_t t = 1000ull;
    for (int i = 0; i < 64 && g.active; ++i) {
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        if (out.emitScroll) {
            if (out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN) { assert(out.scrollDy < 0); began++; }
            else if (out.scrollPhase == SHENG_SCROLL_PHASE_CHANGED) { assert(out.scrollDy < 0); changed++; }
            else if (out.scrollPhase == SHENG_SCROLL_PHASE_ENDED) { assert(out.scrollDy == 0 && out.stopTimer == 1u); ended++; }
            else { assert(false); }
            totalDy += out.scrollDy;
        }
    }
    assert(g.active == 0u && g.phaseOpen == 0u && began == 1 && changed > 5 && ended == 1);
    assert(totalDy == -(int32_t)SHENG_PEN_BTN_GLIDE_TOTAL_PT);

    // 2. 0 ms Continuous HELD glide (SCROLL_UP): immediate BEGAN at 0 ms, glides continuously while held,
    //    smoothly eases to ENDED (0) after stop_hold
    sheng_pen_btn_glide_start_hold(&g, 0, 1.0, 3000ull, &out);
    assert(out.emitScroll == 1u && out.scrollDy > 0 && out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN);
    assert(out.startTimer == 1u && g.active == 1u && g.held == 1u && g.phaseOpen == 1u);
    int32_t holdTotal = out.scrollDy;

    t = 3000ull;
    for (int i = 0; i < 30; ++i) { // hold for 240 ms
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        assert(g.active == 1u && out.stopTimer == 0u);
        if (out.emitScroll) {
            assert(out.scrollPhase == SHENG_SCROLL_PHASE_CHANGED && out.scrollDy > 0);
            holdTotal += out.scrollDy;
        }
    }
    assert(holdTotal > 300);

    // Release key -> closes scroll phase with ENDED (0), then native momentum coast to MOMENTUM_END (0)
    sheng_pen_btn_glide_stop_hold(&g, t, &out);
    assert(g.held == 0u && g.active == 1u && g.phaseOpen == 0u);
    assert(out.emitScroll == 1u && out.scrollDy == 0 && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED);
    assert(out.momentumPhase == SHENG_MOMENTUM_NONE);

    int momBegin = 0, momCont = 0, momEnd = 0;
    for (int i = 0; i < 200 && g.active; ++i) {
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        if (out.emitScroll) {
            assert(out.scrollPhase == SHENG_SCROLL_PHASE_NONE);
            if (out.momentumPhase == SHENG_MOMENTUM_BEGIN) {
                assert(out.scrollDy > 0);
                momBegin++;
            } else if (out.momentumPhase == SHENG_MOMENTUM_CONTINUE) {
                assert(out.scrollDy > 0);
                momCont++;
            } else if (out.momentumPhase == SHENG_MOMENTUM_END) {
                assert(out.scrollDy == 0 && out.stopTimer == 1u);
                momEnd++;
            } else {
                assert(false);
            }
        }
    }
    assert(momBegin == 1 && momCont > 5 && momEnd == 1);
    assert(g.active == 0u && g.phaseOpen == 0u && g.momentumPhaseOpen == 0u);

    // 3. Cancel mid-hold terminates immediately with balanced ENDED (0)
    sheng_pen_btn_glide_start_hold(&g, 1, 1.2, 6000ull, &out);
    assert(g.phaseOpen == 1u);
    sheng_pen_btn_glide_cancel(&g, &out);
    assert(out.stopTimer == 1u && out.emitScroll == 1u && out.scrollDy == 0);
    assert(out.scrollPhase == SHENG_SCROLL_PHASE_ENDED && g.active == 0u && g.phaseOpen == 0u);

    printf("[PASS] test_v3_button_scroll_glide_impulse_and_hold\n");
}

// ============================================================================
// v3.0.0 Kernel Sysctl Allowlist, Bounds (LOW-3) & Diff Batch Builder Tests
// ============================================================================

static void test_v3_sysctl_allowlist_and_diff_batch() {
    ShengPenKernelSysctlId id = SHENG_SYSCTL_NONE;
    int32_t clamped = 0;
    char buf[96];

    // 1. Strict bounds including LOW-3 (lift_drop max == 90), tap_slop max == 200, pmax 1024..16383
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_hover_move", 0, &id, &clamped) == 1 && clamped == 0);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_hover_move", 1, &id, &clamped) == 1 && clamped == 1);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_hover_move", 2, &id, &clamped) == 0 && clamped == 1);

    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_lift_drop", 0, &id, &clamped) == 1 && clamped == 0);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_lift_drop", 55, &id, &clamped) == 1 && clamped == 55);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_lift_drop", 90, &id, &clamped) == 1 && clamped == 90);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_lift_drop", 91, &id, &clamped) == 0 && clamped == 90);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_lift_drop", -1, &id, &clamped) == 0 && clamped == 0);

    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_tap_slop", 0, &id, &clamped) == 1 && clamped == 0);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_tap_slop", 200, &id, &clamped) == 1 && clamped == 200);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_tap_slop", 201, &id, &clamped) == 0 && clamped == 200);

    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 1024, &id, &clamped) == 1 && clamped == 1024);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 4095, &id, &clamped) == 1 && clamped == 4095);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 8191, &id, &clamped) == 1 && clamped == 8191);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 16383, &id, &clamped) == 1 && clamped == 16383);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 1023, &id, &clamped) == 0 && clamped == 1024);
    assert(sheng_pen_sysctl_validate("kern.unixnu_pen_pmax", 16384, &id, &clamped) == 0 && clamped == 16383);

    // 2. Reject unknown OIDs and injection payloads
    const char *badKeys[] = {
        nullptr, "", "kern.ostype", "kern.unixnu_disp_diag",
        "kern.unixnu_pen_hover_move; id",
        "kern.unixnu_pen_hover_move$(whoami)",
        "kern.unixnu_pen_hover_move\" && reboot",
        "kern.unixnu_pen_pmax\n"
    };
    for (size_t i = 0; i < sizeof(badKeys) / sizeof(badKeys[0]); ++i) {
        assert(sheng_pen_sysctl_validate(badKeys[i], 1, &id, &clamped) == 0);
        assert(sheng_pen_sysctl_format_assignment(badKeys[i], 1, buf, sizeof(buf)) == 0);
        assert(buf[0] == '\0');
    }

    // 3. Diff batch builder: tablet -> drawing writes ONLY hover_move=1 and tap_slop=40!
    ShengPenProfile tab, drw;
    sheng_pen_profile_init_tablet(&tab);
    sheng_pen_profile_init_drawing(&drw);

    ShengPenSysctlBatch batch;
    // Identical target & current -> 0 writes!
    sheng_pen_sysctl_build_diff_batch(&tab.kernelFeel, &tab.kernelFeel, SHENG_PEN_SYSCTL_MASK_ALL, &batch);
    assert(batch.count == 0u);

    // Tablet -> Drawing diff
    sheng_pen_sysctl_build_diff_batch(&drw.kernelFeel, &tab.kernelFeel, SHENG_PEN_SYSCTL_MASK_ALL, &batch);
    assert(batch.count == 2u);
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_hover_move=1") == 0);
    assert(strcmp(batch.assignments[1], "kern.unixnu_pen_tap_slop=40") == 0);

    // Partial kernel availability mask -> skips unavailable OIDs cleanly
    sheng_pen_sysctl_build_diff_batch(&drw.kernelFeel, &tab.kernelFeel, SHENG_PEN_SYSCTL_MASK_HOVER_MOVE, &batch);
    assert(batch.count == 1u);
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_hover_move=1") == 0);

    // Out-of-bounds target values get safely clamped before formatting
    ShengPenKernelFeelConfig wildTarget = { 1u, 99, 150, 500, 99999 };
    ShengPenKernelFeelConfig zeroCur    = { 1u, 0,  0,   0,   1024 };
    sheng_pen_sysctl_build_diff_batch(&wildTarget, &zeroCur, SHENG_PEN_SYSCTL_MASK_ALL, &batch);
    assert(batch.count == 4u);
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_hover_move=1") == 0);
    assert(strcmp(batch.assignments[1], "kern.unixnu_pen_lift_drop=90") == 0);
    assert(strcmp(batch.assignments[2], "kern.unixnu_pen_tap_slop=200") == 0);
    assert(strcmp(batch.assignments[3], "kern.unixnu_pen_pmax=16383") == 0);

    // Pressure preset mapping
    assert(sheng_pen_sysctl_pmax_to_preset_index(3000) == 0);
    assert(sheng_pen_sysctl_pmax_to_preset_index(4095) == 1);
    assert(sheng_pen_sysctl_pmax_to_preset_index(6000) == 2);
    assert(sheng_pen_sysctl_pmax_to_preset_index(8191) == 3);
    assert(sheng_pen_sysctl_preset_index_to_pmax(0) == 3000);
    assert(sheng_pen_sysctl_preset_index_to_pmax(1) == 4095);
    assert(sheng_pen_sysctl_preset_index_to_pmax(2) == 6000);
    assert(sheng_pen_sysctl_preset_index_to_pmax(3) == 8191);

    printf("[PASS] test_v3_sysctl_allowlist_and_diff_batch\n");
}

// ============================================================================
// Stage-1 Blind-Review Regression Tests (H-1, H-2, M-2, L-1)
// ============================================================================

static bool isValidUtf8(const char *s) {
    if (!s) return false;
    const unsigned char *p = (const unsigned char *)s;
    while (*p) {
        if (*p < 0x80u) {
            ++p;
        } else if ((*p & 0xE0u) == 0xC0u) {
            if ((p[1] & 0xC0u) != 0x80u || *p < 0xC2u) return false;
            p += 2;
        } else if ((*p & 0xF0u) == 0xE0u) {
            if ((p[1] & 0xC0u) != 0x80u || (p[2] & 0xC0u) != 0x80u) return false;
            if (*p == 0xE0u && p[1] < 0xA0u) return false;
            if (*p == 0xEDu && p[1] >= 0xA0u) return false;
            p += 3;
        } else if ((*p & 0xF8u) == 0xF0u) {
            if ((p[1] & 0xC0u) != 0x80u || (p[2] & 0xC0u) != 0x80u || (p[3] & 0xC0u) != 0x80u) return false;
            if (*p == 0xF0u && p[1] < 0x90u) return false;
            if (*p > 0xF4u || (*p == 0xF4u && p[1] >= 0x90u)) return false;
            p += 4;
        } else {
            return false;
        }
    }
    return true;
}

static void test_v3_h1_utf8_truncation_safety() {
    // 1. "A" + 21 Chinese characters (1 + 21*3 = 64 bytes) truncated into 64-byte cap -> 61 valid bytes
    const char *zh64 = "A"
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x83\x85\xE6\x99\xAF\xE6\xA8\xA1\xE5\xBC\x8F\xE6\xB5\x8B"
        "\xE8\xAF\x95\xE5\x90\x8D\xE7\xA7\xB0\xE4\xB8\xAD\xE6\x96\x87\xE6\x83\x85\xE6\x99\xAF"
        "\xE6\xA8\xA1\xE5\xBC\x8F\xE6\xB5\x8B\xE8\xAF\x95\xE5\x90\x8D\xE7\xA7\xB0\xE5\xA4\x9A";
    assert(strlen(zh64) == 64u);

    char buf64[SHENG_PEN_PROFILE_NAME_CAP];
    sheng_pen_copy_str(buf64, sizeof(buf64), zh64);
    assert(strlen(buf64) == 61u);
    assert(isValidUtf8(buf64));

    // 2. "AB" + 21 Chinese chars (65 bytes) -> 62 valid bytes (drops lonely lead byte at index 62)
    const char *zh65 = "AB"
        "\xE4\xB8\xAD\xE6\x96\x87\xE6\x83\x85\xE6\x99\xAF\xE6\xA8\xA1\xE5\xBC\x8F\xE6\xB5\x8B"
        "\xE8\xAF\x95\xE5\x90\x8D\xE7\xA7\xB0\xE4\xB8\xAD\xE6\x96\x87\xE6\x83\x85\xE6\x99\xAF"
        "\xE6\xA8\xA1\xE5\xBC\x8F\xE6\xB5\x8B\xE8\xAF\x95\xE5\x90\x8D\xE7\xA7\xB0\xE5\xA4\x9A";
    assert(strlen(zh65) == 65u);
    sheng_pen_copy_str(buf64, sizeof(buf64), zh65);
    assert(strlen(buf64) == 62u);
    assert(isValidUtf8(buf64));

    // 3. Exact 21 Chinese chars (63 bytes) -> preserved completely (63 bytes)
    const char *zh63 = zh64 + 1;
    assert(strlen(zh63) == 63u);
    sheng_pen_copy_str(buf64, sizeof(buf64), zh63);
    assert(strlen(buf64) == 63u);
    assert(isValidUtf8(buf64));

    // 4. 4-byte emoji (U+1F58A = F0 9F 96 8A) truncated across every possible cap (2, 3, 4, 5)
    const char *emoji = "\xF0\x9F\x96\x8A" "Pen";
    char tiny2[2], tiny3[3], tiny4[4], tiny5[5];
    sheng_pen_copy_str(tiny2, sizeof(tiny2), emoji); assert(strlen(tiny2) == 0u && isValidUtf8(tiny2));
    sheng_pen_copy_str(tiny3, sizeof(tiny3), emoji); assert(strlen(tiny3) == 0u && isValidUtf8(tiny3));
    sheng_pen_copy_str(tiny4, sizeof(tiny4), emoji); assert(strlen(tiny4) == 0u && isValidUtf8(tiny4));
    sheng_pen_copy_str(tiny5, sizeof(tiny5), emoji); assert(strlen(tiny5) == 4u && isValidUtf8(tiny5));

    // 5. sheng_pen_store_rename with 64-byte & 100-byte Chinese names -> always valid UTF-8!
    ShengPenProfileStore store;
    sheng_pen_store_init_default(&store);
    char cid[SHENG_PEN_PROFILE_ID_CAP];
    int idx = sheng_pen_store_add_custom(&store, "tablet", nullptr, cid, sizeof(cid));
    assert(idx >= 0);

    assert(sheng_pen_store_rename(&store, cid, zh64) == 1);
    assert(strlen(store.profiles[idx].name) == 61u);
    assert(isValidUtf8(store.profiles[idx].name));

    assert(sheng_pen_store_rename(&store, cid, zh65) == 1);
    assert(strlen(store.profiles[idx].name) == 62u);
    assert(isValidUtf8(store.profiles[idx].name));

    // Trailing spaces + overlong Chinese string
    char padded[2 + 64 + 63 + 2 + 1];
    snprintf(padded, sizeof(padded), "  %s%s  ", zh64, zh63);
    assert(sheng_pen_store_rename(&store, cid, padded) == 1);
    assert(strlen(store.profiles[idx].name) <= 63u && strlen(store.profiles[idx].name) > 0u);
    assert(isValidUtf8(store.profiles[idx].name));

    printf("[PASS] test_v3_h1_utf8_truncation_safety\n");
}

static void test_v3_h2_0ms_profile_switch_preserves_correlator_and_b21() {
    // Profile A: Lower (0x4E) has longAction = SWITCH_PROFILE_TARGET -> Profile B
    // (fires mid-hold on timer while button is STILL physically held!).
    // Profile B: Lower (0x4E) has NONE / NONE (unbound in destination profile!).
    ShengPenProfile profA, profB;
    sheng_pen_profile_init_tablet(&profA);
    profA.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_UNDO;
    profA.keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_SWITCH_PROFILE_TARGET;
    sheng_pen_copy_str(profA.keys[SHENG_PEN_KEY_LOWER].longTargetProfileId,
                       sizeof(profA.keys[SHENG_PEN_KEY_LOWER].longTargetProfileId), "drawing");

    sheng_pen_profile_init_drawing(&profB);
    profB.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_NONE;
    profB.keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_NONE;

    ShengPenKeyCorrelator corr;
    sheng_pen_key_correlator_init(&corr);
    ShengPenKeyEngine ke;
    sheng_pen_key_engine_init(&ke);
    ShengPenKeyEngineOutput kOut;

    // 1. Focus Pen Lower KeyDown arrives in Profile A -> matched & arms long-press timer
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_LOWER, 1, 1000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 1005ull) == 1);
    assert(sheng_pen_key_correlator_is_slot_intercepted(&corr, SHENG_PEN_KEY_LOWER) == 1);
    sheng_pen_key_engine_on_down(&ke, &profA, SHENG_PEN_KEY_LOWER, 0, 1005ull, &kOut);
    assert(kOut.startTimer == 1u && kOut.cmd == SHENG_KEY_CMD_NONE);
    const uint64_t gSwitch = kOut.timerGeneration;

    // Long-press timer fires at t=1425ms while button is STILL physically held -> SWITCH_PROFILE_TARGET
    sheng_pen_key_engine_on_timer(&ke, &profA, SHENG_PEN_KEY_LOWER, gSwitch, &kOut);
    assert(kOut.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && kOut.action == SHENG_ACT_SWITCH_PROFILE_TARGET);

    // 2. Profile switches asynchronously at t=1426ms while button is STILL physically held!
    //    Key engine resets cleanly, while correlator MUST NOT be wiped (H-2 fix).
    uint8_t cTimers = 0u, sGlide = 0u, sHold = 0u;
    sheng_pen_key_engine_reset_all(&ke, &cTimers, &sGlide, &sHold);
    assert(sheng_pen_key_correlator_is_slot_intercepted(&corr, SHENG_PEN_KEY_LOWER) == 1);

    // 3. Held auto-repeat in Profile B (where Lower is NONE!) MUST still be matched & swallowed
    assert(sheng_pen_key_correlator_is_slot_intercepted(&corr, SHENG_PEN_KEY_LOWER) == 1);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 1, 1600ull) == 1);
    sheng_pen_key_engine_on_down(&ke, &profB, SHENG_PEN_KEY_LOWER, 1, 1600ull, &kOut);
    assert(kOut.cmd == SHENG_KEY_CMD_NONE);

    // 4. Physical KeyUp arrives at t=1650ms -> MUST match correlator (so B2-1 r2 baseline resync runs!)
    //    and clear cgInterceptedActive[LOWER] back to 0!
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 1650ull) == 1);
    assert(sheng_pen_key_correlator_is_slot_intercepted(&corr, SHENG_PEN_KEY_LOWER) == 0);
    sheng_pen_key_engine_on_up(&ke, &profB, SHENG_PEN_KEY_LOWER, 1650ull, &kOut);
    assert(kOut.cmd == SHENG_KEY_CMD_NONE);

    // 5. Subsequent Xiaomi Magnetic Keyboard PageDown (no pen HID report) MUST NOT be hijacked!
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 1700ull) == 0);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 1740ull) == 0);

    printf("[PASS] test_v3_h2_0ms_profile_switch_preserves_correlator_and_b21\n");
}

static void test_v3_m2_sysctl_coalescer_rapid_switch_convergence() {
    ShengPenProfile tab, drw, custom;
    sheng_pen_profile_init_tablet(&tab);   // hover=0, lift=55, tapSlop=90, pmax=4095
    sheng_pen_profile_init_drawing(&drw);  // hover=1, lift=55, tapSlop=40, pmax=4095
    sheng_pen_profile_init_tablet(&custom);
    custom.kernelFeel.hoverMove = 1;
    custom.kernelFeel.liftDrop  = 30;
    custom.kernelFeel.tapSlop   = 120;
    custom.kernelFeel.pmax      = 8191;

    ShengPenSysctlCoalescer coal;
    sheng_pen_sysctl_coalescer_init(&coal);
    ShengPenSysctlBatch batch;

    // 1. Rapid tablet -> drawing -> tablet while Switch #1 (drawing) is already in flight:
    //    Kernel starts at tablet.
    ShengPenKernelFeelConfig kernelLive = tab.kernelFeel;
    uint64_t gen1 = sheng_pen_sysctl_coalescer_submit(&coal, &drw.kernelFeel);
    // Worker #1 begins on serial queue and executes drawing write (kernel becomes drawing)
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, gen1, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 1);
    assert(batch.count == 2u);
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_hover_move=1") == 0);
    assert(strcmp(batch.assignments[1], "kern.unixnu_pen_tap_slop=40") == 0);

    // While Worker #1 is running sudo -n, user rapidly switches back to tablet!
    uint64_t gen2 = sheng_pen_sysctl_coalescer_submit(&coal, &tab.kernelFeel);
    assert(gen2 > gen1 && coal.latestGen == gen2);

    // Worker #1 finishes -> kernel live state is now drawing!
    kernelLive = drw.kernelFeel;

    // Worker #2 now starts strictly AFTER Worker #1 on serial queue, reads live kernel (drawing!),
    // computes diff against tablet, and converges kernel back to tablet!
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, gen2, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 1);
    assert(batch.count == 2u);
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_hover_move=0") == 0);
    assert(strcmp(batch.assignments[1], "kern.unixnu_pen_tap_slop=90") == 0);

    // 2. Rapid 5-hop cycling (g1 -> g2 -> g3 -> g4 -> g5): intermediate superseded gens return 0!
    uint64_t g1 = sheng_pen_sysctl_coalescer_submit(&coal, &drw.kernelFeel);
    uint64_t g2 = sheng_pen_sysctl_coalescer_submit(&coal, &tab.kernelFeel);
    uint64_t g3 = sheng_pen_sysctl_coalescer_submit(&coal, &drw.kernelFeel);
    uint64_t g4 = sheng_pen_sysctl_coalescer_submit(&coal, &tab.kernelFeel);
    uint64_t g5 = sheng_pen_sysctl_coalescer_submit(&coal, &custom.kernelFeel);

    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, g1, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 0);
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, g2, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 0);
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, g3, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 0);
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, g4, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 0);
    // Only final g5 runs and computes exact diff against live kernel (drawing -> custom)
    assert(sheng_pen_sysctl_coalescer_prepare_batch(&coal, g5, &kernelLive, SHENG_PEN_SYSCTL_MASK_ALL, &batch) == 1);
    assert(batch.count == 3u); // lift_drop=30, tap_slop=120, pmax=8191 (hover_move already 1)
    assert(strcmp(batch.assignments[0], "kern.unixnu_pen_lift_drop=30") == 0);
    assert(strcmp(batch.assignments[1], "kern.unixnu_pen_tap_slop=120") == 0);
    assert(strcmp(batch.assignments[2], "kern.unixnu_pen_pmax=8191") == 0);

    printf("[PASS] test_v3_m2_sysctl_coalescer_rapid_switch_convergence\n");
}

static void test_v3_l1_simultaneous_2button_glide_direction_match() {
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenButtonGlideOutput out;

    // 1. Hold Lower (SCROLL_DOWN) -> starts DOWN glide
    sheng_pen_btn_glide_start_hold(&g, 1, 1.0, 1000ull, &out);
    assert(g.active == 1u && g.held == 1u && g.scrollDown == 1);

    // 2. While holding Lower, press Upper (SCROLL_UP) -> smoothly closes DOWN and starts UP glide
    sheng_pen_btn_glide_start_hold(&g, 0, 1.0, 1040ull, &out);
    assert(out.emitCancelPrev == 1u && out.prevClosePhase == SHENG_SCROLL_PHASE_ENDED);
    assert(g.active == 1u && g.held == 1u && g.scrollDown == 0);

    // 3. Release Lower (DOWN) first -> MUST NOT stop Upper's active UP glide!
    sheng_pen_btn_glide_stop_hold_for_dir(&g, 1, 1080ull, &out);
    assert(g.active == 1u && g.held == 1u && g.scrollDown == 0);

    // 4. Release Upper (UP) -> closes scroll phase ENDED (0), then momentum coasts to MOMENTUM_END (0)
    sheng_pen_btn_glide_stop_hold_for_dir(&g, 0, 1120ull, &out);
    assert(g.active == 1u && g.held == 0u && g.phaseOpen == 0u);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED && out.momentumPhase == SHENG_MOMENTUM_NONE);
    uint64_t t = 1120ull;
    int momEnd = 0;
    for (int i = 0; i < 200 && g.active; ++i) {
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        if (out.emitScroll && out.momentumPhase == SHENG_MOMENTUM_END) momEnd++;
    }
    assert(momEnd == 1 && g.active == 0u && g.phaseOpen == 0u && g.momentumPhaseOpen == 0u);

    printf("[PASS] test_v3_l1_simultaneous_2button_glide_direction_match\n");
}

// ============================================================================
// v3.0.1 Regression Tests (Scroll Smoothness, Momentum Phases, Bounds & Guards)
// ============================================================================

static void test_v301_button_glide_quick_tap_and_momentum_phases() {
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenButtonGlideOutput out;

    // 1. Quick tap (48 ms < 160 ms) at Tablet default 1.2x speed:
    //    Verifies BEGAN -> CHANGED* -> ENDED (0) -> MOMENTUM_BEGIN -> MOMENTUM_CONTINUE* -> MOMENTUM_END (0)
    //    and smooth completion targeting >= 360 * 1.2 = 432 pt feel.
    sheng_pen_btn_glide_start_hold(&g, 1, SHENG_PEN_SENSITIVITY_DEFAULT, 1000ull, &out);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN && out.momentumPhase == SHENG_MOMENTUM_NONE);
    int32_t totalDy = out.scrollDy;

    uint64_t t = 1000ull;
    for (int i = 0; i < 6; ++i) { // 48 ms quick tap
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        if (out.emitScroll) {
            assert(out.scrollPhase == SHENG_SCROLL_PHASE_CHANGED && out.momentumPhase == SHENG_MOMENTUM_NONE);
            totalDy += out.scrollDy;
        }
    }

    sheng_pen_btn_glide_stop_hold(&g, t, &out);
    assert(out.emitScroll == 1u && out.scrollDy == 0);
    assert(out.scrollPhase == SHENG_SCROLL_PHASE_ENDED && out.momentumPhase == SHENG_MOMENTUM_NONE);
    assert(g.phaseOpen == 0u && g.momentumPhaseOpen == 0u && g.active == 1u);

    int momBegin = 0, momCont = 0, momEnd = 0;
    for (int i = 0; i < 300 && g.active; ++i) {
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        if (out.emitScroll) {
            assert(out.scrollPhase == SHENG_SCROLL_PHASE_NONE);
            if (out.momentumPhase == SHENG_MOMENTUM_BEGIN) {
                assert(out.scrollDy < 0);
                momBegin++;
            } else if (out.momentumPhase == SHENG_MOMENTUM_CONTINUE) {
                assert(out.scrollDy < 0);
                momCont++;
            } else if (out.momentumPhase == SHENG_MOMENTUM_END) {
                assert(out.scrollDy == 0 && out.stopTimer == 1u);
                momEnd++;
            } else {
                assert(false);
            }
            totalDy += out.scrollDy;
        }
    }
    assert(momBegin == 1 && momCont > 10 && momEnd == 1);
    assert(g.active == 0u && g.phaseOpen == 0u && g.momentumPhaseOpen == 0u);
    // Should smoothly complete near 360 * 1.2 = 432 pt (allow +/- 15% for discrete 8ms steps)
    assert(totalDy <= -390 && totalDy >= -520);

    // 2. Starting a new hold glide while previous glide is in MOMENTUM cleanly closes
    //    the prior momentum phase with MOMENTUM_END before emitting new BEGAN!
    sheng_pen_btn_glide_start_hold(&g, 1, 1.0, 5000ull, &out);
    sheng_pen_btn_glide_tick(&g, 5016ull, &out);
    sheng_pen_btn_glide_stop_hold(&g, 5024ull, &out);
    sheng_pen_btn_glide_tick(&g, 5032ull, &out);
    assert(out.momentumPhase == SHENG_MOMENTUM_BEGIN && g.momentumPhaseOpen == 1u);

    sheng_pen_btn_glide_start_hold(&g, 0, 1.0, 5040ull, &out);
    assert(out.emitCancelPrev == 1u && out.prevClosePhase == SHENG_SCROLL_PHASE_NONE);
    assert(out.prevCloseMomentumPhase == SHENG_MOMENTUM_END);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_BEGAN && out.scrollDy > 0);
    assert(g.phaseOpen == 1u && g.momentumPhaseOpen == 0u);

    // 3. Cancelling mid-momentum closes with balanced MOMENTUM_END (0)
    sheng_pen_btn_glide_stop_hold(&g, 5064ull, &out);
    sheng_pen_btn_glide_tick(&g, 5072ull, &out);
    assert(g.momentumPhaseOpen == 1u);
    sheng_pen_btn_glide_cancel(&g, &out);
    assert(out.stopTimer == 1u && out.emitScroll == 1u && out.scrollDy == 0);
    assert(out.scrollPhase == SHENG_SCROLL_PHASE_NONE && out.momentumPhase == SHENG_MOMENTUM_END);
    assert(g.active == 0u && g.phaseOpen == 0u && g.momentumPhaseOpen == 0u);

    printf("[PASS] test_v301_button_glide_quick_tap_and_momentum_phases\n");
}

static void test_v301_button_glide_low_speed_non_inversion() {
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenButtonGlideOutput out;

    // Low speed (0.5x < old 0.82 inversion threshold): held velocity is 550 pt/s -> ~690 pt/s.
    // Releasing MUST NEVER accelerate holdVel above its held velocity!
    sheng_pen_btn_glide_start_hold(&g, 1, 0.5, 1000ull, &out);
    assert(fabs(g.holdVel) <= 550.1);
    sheng_pen_btn_glide_tick(&g, 1008ull, &out);
    sheng_pen_btn_glide_tick(&g, 1016ull, &out);
    const double velBeforeRelease = fabs(g.holdVel);
    assert(velBeforeRelease < 900.0);

    sheng_pen_btn_glide_stop_hold(&g, 1024ull, &out);
    assert(fabs(g.holdVel) <= velBeforeRelease + 1e-6);
    assert(out.emitScroll == 1u && out.scrollPhase == SHENG_SCROLL_PHASE_ENDED);

    // Subsequent momentum ticks strictly decelerate and complete smoothly with balanced phases
    double prevVel = fabs(g.holdVel);
    uint64_t t = 1024ull;
    int momBegin = 0, momEnd = 0;
    int32_t totalDy = g.emittedDy;
    for (int i = 0; i < 300 && g.active; ++i) {
        t += SHENG_PEN_BTN_GLIDE_STEP_MS;
        sheng_pen_btn_glide_tick(&g, t, &out);
        assert(fabs(g.holdVel) <= prevVel + 1e-6);
        prevVel = fabs(g.holdVel);
        if (out.emitScroll) {
            if (out.momentumPhase == SHENG_MOMENTUM_BEGIN) momBegin++;
            else if (out.momentumPhase == SHENG_MOMENTUM_END) momEnd++;
            totalDy += out.scrollDy;
        }
    }
    assert(momBegin == 1 && momEnd == 1 && g.active == 0u);
    // At 0.5x, 360 * 0.5 = 180 pt target
    assert(totalDy <= -155 && totalDy >= -240);

    printf("[PASS] test_v301_button_glide_low_speed_non_inversion\n");
}

static void test_v301_defaults_and_sysctl_bounds() {
    assert(fabs(SHENG_PEN_SENSITIVITY_DEFAULT - 1.2) < 1e-9);
    assert(SHENG_PEN_SYSCTL_TAP_SLOP_MAX == 200);

    ShengPenProfileStore store;
    sheng_pen_store_init_default(&store);
    assert(fabs(store.profiles[0].scrollSpeed - 1.2) < 1e-9);
    assert(fabs(store.profiles[1].scrollSpeed - 1.2) < 1e-9);

    store.profiles[0].scrollSpeed = 2.4;
    assert(sheng_pen_store_reset_builtin(&store, "tablet") == 1);
    assert(fabs(store.profiles[0].scrollSpeed - 1.2) < 1e-9);

    printf("[PASS] test_v301_defaults_and_sysctl_bounds\n");
}

static void test_v301_proximity_leave_and_b22_stray_move_guard() {
    ShengPenProfile p;
    sheng_pen_profile_init_tablet(&p);

    // 1. Proximity leave cancels PENDING/SCROLLING touch scroll WITHOUT touching an active button glide
    ShengPenScrollEngine eng;
    sheng_pen_scroll_engine_init(&eng);
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenScrollOutput sOut;
    ShengPenButtonGlideOutput gOut;

    sheng_pen_btn_glide_start_hold(&g, 1, 1.2, 1000ull, &gOut);
    assert(g.active == 1u && g.phaseOpen == 1u);
    sheng_pen_scroll_on_proximity_leave(&eng, 1016ull, &sOut);
    // Button glide continues cleanly across proximity leave!
    sheng_pen_btn_glide_tick(&g, 1024ull, &gOut);
    assert(g.active == 1u && gOut.emitScroll == 1u && gOut.scrollPhase == SHENG_SCROLL_PHASE_CHANGED);
    sheng_pen_btn_glide_stop_hold(&g, 1040ull, &gOut);
    assert(gOut.scrollPhase == SHENG_SCROLL_PHASE_ENDED);
    sheng_pen_btn_glide_cancel(&g, &gOut);
    assert(g.active == 0u);

    // 2. B2-2 stray-move guard: ignore non-stylus MouseMoved while left button is still pressed
    sheng_pen_scroll_on_down(&eng, &p, 300.0, 500.0, 2000ull, SHENG_DRAG_SMART_SCROLL, &sOut);
    assert(eng.state == SHENG_SCROLL_STATE_PENDING);
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 0, 1) == 1); // stray trackpad/air-mouse -> IGNORE!
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 0, 0) == 0); // physical left up -> allow B2-2 heal
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 1, 1) == 0); // stylus hover move -> allow B2-2 heal
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 1, 0, 0, 1) == 0); // actual drag -> never ignored

    sheng_pen_scroll_on_move(&eng, &p, 300.0, 470.0, 2016ull, 1, 0, &sOut);
    assert(eng.state == SHENG_SCROLL_STATE_SCROLLING);
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 0, 1) == 1); // stray move during SCROLLING -> IGNORE!
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 0, 0) == 0); // missed LeftUp -> allow B2-2 heal
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 1, 0, 1) == 0); // hold-scroll key down -> never ignored

    // In IDLE, guard returns 0
    sheng_pen_scroll_on_cancel_all(&eng, &sOut);
    assert(eng.state == SHENG_SCROLL_STATE_IDLE);
    assert(sheng_pen_scroll_should_ignore_stray_move(&eng, 0, 0, 0, 1) == 0);

    printf("[PASS] test_v301_proximity_leave_and_b22_stray_move_guard\n");
}

static void test_v301_button_glide_phase_balance_fuzz() {
    // 20,000-step deterministic PRNG adversarial fuzzer verifying strict macOS
    // scrollPhase / momentumPhase state invariants across all glide operations.
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    uint64_t rng = 0x9E3779B97F4A7C15ull;
    uint64_t t = 10000ull;
    int scrollOpen = 0;
    int momOpen = 0;

    auto verifyEmit = [&](ShengPenScrollPhase sp, ShengPenMomentumPhase mp) {
        if (sp == SHENG_SCROLL_PHASE_BEGAN) {
            assert(scrollOpen == 0 && momOpen == 0 && mp == SHENG_MOMENTUM_NONE);
            scrollOpen = 1;
        } else if (sp == SHENG_SCROLL_PHASE_CHANGED) {
            assert(scrollOpen == 1 && momOpen == 0 && mp == SHENG_MOMENTUM_NONE);
        } else if (sp == SHENG_SCROLL_PHASE_ENDED) {
            assert(scrollOpen == 1 && momOpen == 0 && mp == SHENG_MOMENTUM_NONE);
            scrollOpen = 0;
        } else if (sp == SHENG_SCROLL_PHASE_NONE) {
            if (mp == SHENG_MOMENTUM_BEGIN) {
                assert(scrollOpen == 0 && momOpen == 0);
                momOpen = 1;
            } else if (mp == SHENG_MOMENTUM_CONTINUE) {
                assert(scrollOpen == 0 && momOpen == 1);
            } else if (mp == SHENG_MOMENTUM_END) {
                assert(scrollOpen == 0 && momOpen == 1);
                momOpen = 0;
            }
        } else {
            assert(false);
        }
    };

    for (int step = 0; step < 20000; ++step) {
        rng ^= rng >> 12; rng ^= rng << 25; rng ^= rng >> 27;
        uint64_t r = rng * 0x2545F4914F6CDD1Dull;
        t += (r % 16ull) + 1ull;
        uint32_t op = (uint32_t)((r >> 16) % 10u);
        int dir = (int)((r >> 24) & 1u);
        double spd = 0.5 + (double)((r >> 28) % 26u) * 0.1;

        ShengPenButtonGlideOutput out;
        if (op <= 3u) {
            sheng_pen_btn_glide_tick(&g, t, &out);
        } else if (op == 4u || op == 5u) {
            sheng_pen_btn_glide_start_hold(&g, dir, spd, t, &out);
        } else if (op == 6u) {
            sheng_pen_btn_glide_stop_hold_for_dir(&g, dir, t, &out);
        } else if (op == 7u) {
            sheng_pen_btn_glide_stop_hold(&g, t, &out);
        } else if (op == 8u) {
            sheng_pen_btn_glide_start_impulse(&g, dir, t, &out);
        } else {
            sheng_pen_btn_glide_cancel(&g, &out);
        }

        if (out.emitCancelPrev) {
            verifyEmit(out.prevClosePhase, out.prevCloseMomentumPhase);
        }
        if (out.emitScroll) {
            verifyEmit(out.scrollPhase, out.momentumPhase);
        }
    }

    ShengPenButtonGlideOutput finalOut;
    sheng_pen_btn_glide_cancel(&g, &finalOut);
    if (finalOut.emitScroll) {
        verifyEmit(finalOut.scrollPhase, finalOut.momentumPhase);
    }
    assert(scrollOpen == 0 && momOpen == 0 && g.active == 0u);
    printf("[PASS] test_v301_button_glide_phase_balance_fuzz (20,000 steps, 0 imbalances)\n");
}

// ============================================================================
// v1.0.0 Regression Tests (Discrete long=NONE, Legacy JSON & Dynamic Tap Mask)
// ============================================================================

static void test_v100_discrete_vs_continuous_long_none_behavior() {
    // 1. Exhaustively verify sheng_pen_action_is_continuous across all 17 actions
    for (int a = 0; a < (int)SHENG_ACT_COUNT; ++a) {
        const int expected = (a == SHENG_ACT_SCROLL_DOWN ||
                              a == SHENG_ACT_SCROLL_UP ||
                              a == SHENG_ACT_HOLD_SCROLL) ? 1 : 0;
        assert(sheng_pen_action_is_continuous((uint8_t)a) == expected);
    }

    ShengPenProfile p;
    sheng_pen_profile_init_tablet(&p);
    p.longPressMs = 420u;
    p.keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_SWITCH_PROFILE_NEXT;
    p.keys[SHENG_PEN_KEY_FOCUS].longAction  = SHENG_ACT_NONE;

    ShengPenKeyEngine ke;
    sheng_pen_key_engine_init(&ke);
    ShengPenKeyEngineOutput out;

    // 2. Discrete short=SWITCH_PROFILE_NEXT + long=NONE:
    //    (a) Tap (< longPressMs) -> fires SWITCH_PROFILE_NEXT on KeyUp
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 1000ull, &out);
    assert(out.startTimer == 1u && out.timerDelayMs == 420u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 1u);
    const uint64_t gTap = out.timerGeneration;
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 1250ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_FIRE_DISCRETE);
    assert(out.action == SHENG_ACT_SWITCH_PROFILE_NEXT);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 0u);
    // Stale timer after tap release must be ignored
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_FOCUS, gTap, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE);

    //    (b) Hold (>= longPressMs, normal timer fire) -> timer emits NONE, slot.active stays 1,
    //        and KeyUp emits NONE (does NOT switch profile!)
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 2000ull, &out);
    assert(out.startTimer == 1u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 1u);
    const uint64_t gHold = out.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &p, SHENG_PEN_KEY_FOCUS, gHold, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 1u && ke.slots[SHENG_PEN_KEY_FOCUS].longFired == 1u);
    // Auto-repeat while held does nothing and keeps active=1
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 1, 2500ull, &out);
    assert(out.cmd == SHENG_KEY_CMD_NONE && ke.slots[SHENG_PEN_KEY_FOCUS].active == 1u);
    // Release after long hold -> cancels cleanly with NONE (never switches profile!)
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 2900ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 0u);

    //    (c) Timer-race hold (held >= longPressMs released before timer callback fires) ->
    //        KeyUp MUST STILL emit NONE (never fall back to shortAction!)
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 3000ull, &out);
    assert(out.startTimer == 1u && out.cmd == SHENG_KEY_CMD_NONE);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 3420ull, &out);
    assert(out.cancelTimer == 1u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 0u);

    // 3. Continuous short=SCROLL_DOWN + long=NONE -> 0 ms instant START_GLIDE_HOLD on KeyDown,
    //    balanced STOP_GLIDE_HOLD on KeyUp + momentum glide handoff!
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_LOWER, 0, 4000ull, &out);
    assert(out.startTimer == 0u && out.cmd == SHENG_KEY_CMD_START_GLIDE_HOLD);
    assert(out.action == SHENG_ACT_SCROLL_DOWN && ke.slots[SHENG_PEN_KEY_LOWER].active == 1u);
    ShengPenButtonGlide g;
    sheng_pen_btn_glide_init(&g);
    ShengPenButtonGlideOutput gOut;
    sheng_pen_btn_glide_start_hold(&g, 1, p.scrollSpeed, 4000ull, &gOut);
    assert(gOut.emitScroll == 1u && gOut.scrollPhase == SHENG_SCROLL_PHASE_BEGAN);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_LOWER, 4120ull, &out);
    assert(out.cancelTimer == 0u && out.cmd == SHENG_KEY_CMD_STOP_GLIDE_HOLD);
    sheng_pen_btn_glide_stop_hold_for_dir(&g, 1, 4120ull, &gOut);
    assert(gOut.emitScroll == 1u && gOut.scrollPhase == SHENG_SCROLL_PHASE_ENDED && g.active == 1u);

    //    Continuous short=HOLD_SCROLL + long=NONE -> 0 ms instant START_HOLD_SCROLL
    p.keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_HOLD_SCROLL;
    p.keys[SHENG_PEN_KEY_UPPER].longAction  = SHENG_ACT_NONE;
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_UPPER, 0, 5000ull, &out);
    assert(out.startTimer == 0u && out.cmd == SHENG_KEY_CMD_START_HOLD_SCROLL);
    assert(sheng_pen_key_engine_is_hold_scroll_active(&ke) == 1);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_UPPER, 5400ull, &out);
    assert(out.cancelTimer == 0u && out.cmd == SHENG_KEY_CMD_STOP_HOLD_SCROLL);
    assert(sheng_pen_key_engine_is_hold_scroll_active(&ke) == 0);

    // 4. Case 3: short=NONE + long=NONE on Focus key -> tracks slot.active = 1 during hold
    //    (keeping B2-1 r2 resync balanced), cleans up on KeyUp with NONE
    p.keys[SHENG_PEN_KEY_FOCUS].shortAction = SHENG_ACT_NONE;
    p.keys[SHENG_PEN_KEY_FOCUS].longAction  = SHENG_ACT_NONE;
    sheng_pen_key_engine_on_down(&ke, &p, SHENG_PEN_KEY_FOCUS, 0, 6000ull, &out);
    assert(out.startTimer == 0u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 1u);
    sheng_pen_key_engine_on_up(&ke, &p, SHENG_PEN_KEY_FOCUS, 6800ull, &out);
    assert(out.cancelTimer == 0u && out.cmd == SHENG_KEY_CMD_NONE);
    assert(ke.slots[SHENG_PEN_KEY_FOCUS].active == 0u);

    printf("[PASS] test_v100_discrete_vs_continuous_long_none_behavior\n");
}

static void test_v100_legacy_json_tolerance_and_dynamic_mouse_tap() {
    // 1. Parsing ShengPenProfileStoreV3 JSON containing stale "enableFocusAirMouse":0
    //    succeeds cleanly without losing built-in or custom profiles.
    const char *legacyJson =
        "{"
        "\"version\":3,"
        "\"activeProfileId\":\"custom_1\","
        "\"enableFocusAirMouse\":0,"
        "\"unknownNested\":{\"a\":[1,true,null,\"ok\"]},"
        "\"profiles\":["
          "{"
            "\"id\":\"tablet\","
            "\"name\":\"\\u5e73\\u677f\\u6a21\\u5f0f\","
            "\"builtin\":true,"
            "\"longPressMs\":450,"
            "\"scrollMode\":2,"
            "\"naturalScroll\":true,"
            "\"momentumEnabled\":true,"
            "\"scrollSpeed\":1.5,"
            "\"dragThresholdPx\":12,"
            "\"bypassBundles\":\"com.apple.freeform,org.kde.krita\","
            "\"keys\":["
              "{\"slot\":1,\"shortAction\":3,\"shortTargetProfileId\":\"\",\"longAction\":0,\"longTargetProfileId\":\"\"},"
              "{\"slot\":2,\"shortAction\":4,\"shortTargetProfileId\":\"\",\"longAction\":0,\"longTargetProfileId\":\"\"},"
              "{\"slot\":3,\"shortAction\":1,\"shortTargetProfileId\":\"\",\"longAction\":7,\"longTargetProfileId\":\"\"}"
            "],"
            "\"kernelFeel\":{\"syncEnabled\":true,\"hoverMove\":0,\"liftDrop\":55,\"tapSlop\":90,\"pmax\":4095}"
          "},"
          "{"
            "\"id\":\"drawing\","
            "\"name\":\"绘图模式\","
            "\"builtin\":true,"
            "\"longPressMs\":420,"
            "\"scrollMode\":0,"
            "\"naturalScroll\":true,"
            "\"momentumEnabled\":true,"
            "\"scrollSpeed\":1.2,"
            "\"dragThresholdPx\":10,"
            "\"keys\":["
              "{\"slot\":1,\"shortAction\":5,\"shortTargetProfileId\":\"\",\"longAction\":0,\"longTargetProfileId\":\"\"},"
              "{\"slot\":2,\"shortAction\":6,\"shortTargetProfileId\":\"\",\"longAction\":0,\"longTargetProfileId\":\"\"},"
              "{\"slot\":3,\"shortAction\":1,\"shortTargetProfileId\":\"\",\"longAction\":7,\"longTargetProfileId\":\"\"}"
            "],"
            "\"kernelFeel\":{\"syncEnabled\":1,\"hoverMove\":1,\"liftDrop\":55,\"tapSlop\":40,\"pmax\":4095}"
          "},"
          "{"
            "\"id\":\"custom_1\","
            "\"name\":\"PDF 阅读\","
            "\"builtin\":false,"
            "\"longPressMs\":500,"
            "\"scrollMode\":0,"
            "\"naturalScroll\":false,"
            "\"momentumEnabled\":true,"
            "\"scrollSpeed\":1.8,"
            "\"dragThresholdPx\":14,"
            "\"keys\":["
              "{\"slot\":1,\"shortAction\":9,\"shortTargetProfileId\":\"\",\"longAction\":16,\"longTargetProfileId\":\"\"},"
              "{\"slot\":2,\"shortAction\":10,\"shortTargetProfileId\":\"\",\"longAction\":0,\"longTargetProfileId\":\"\"},"
              "{\"slot\":3,\"shortAction\":2,\"shortTargetProfileId\":\"drawing\",\"longAction\":7,\"longTargetProfileId\":\"\"}"
            "],"
            "\"kernelFeel\":{\"syncEnabled\":false,\"hoverMove\":0,\"liftDrop\":60,\"tapSlop\":110,\"pmax\":6000}"
          "}"
        "]"
        "}";

    ShengPenProfileStore parsed;
    sheng_pen_store_init_default(&parsed);
    assert(sheng_pen_store_parse_v3_json(legacyJson, &parsed) == 1);
    assert(parsed.count == 3u);
    assert(strcmp(parsed.activeProfileId, "custom_1") == 0);
    assert(strcmp(parsed.profiles[0].id, "tablet") == 0);
    assert(strcmp(parsed.profiles[0].name, "\xE5\xB9\xB3\xE6\x9D\xBF\xE6\xA8\xA1\xE5\xBC\x8F") == 0);
    assert(parsed.profiles[0].longPressMs == 450u);
    assert(fabs(parsed.profiles[0].scrollSpeed - 1.5) < 1e-9);
    assert(parsed.profiles[0].dragThresholdPx == 12.0);
    assert(strcmp(parsed.profiles[0].bypassBundles, "com.apple.freeform,org.kde.krita") == 0);

    assert(strcmp(parsed.profiles[1].id, "drawing") == 0);
    assert(parsed.profiles[1].scrollMode == SHENG_PEN_SCROLL_OFF);
    assert(parsed.profiles[1].keys[SHENG_PEN_KEY_LOWER].shortAction == SHENG_ACT_UNDO);
    assert(parsed.profiles[1].kernelFeel.hoverMove == 1 && parsed.profiles[1].kernelFeel.tapSlop == 40);

    assert(strcmp(parsed.profiles[2].id, "custom_1") == 0);
    assert(strcmp(parsed.profiles[2].name, "PDF 阅读") == 0);
    assert(parsed.profiles[2].builtin == 0u && parsed.profiles[2].longPressMs == 500u);
    assert(parsed.profiles[2].naturalScroll == 0u && fabs(parsed.profiles[2].scrollSpeed - 1.8) < 1e-9);
    assert(parsed.profiles[2].keys[SHENG_PEN_KEY_LOWER].longAction == SHENG_ACT_HOLD_SCROLL);
    assert(parsed.profiles[2].keys[SHENG_PEN_KEY_FOCUS].shortAction == SHENG_ACT_SWITCH_PROFILE_TARGET);
    assert(strcmp(parsed.profiles[2].keys[SHENG_PEN_KEY_FOCUS].shortTargetProfileId, "drawing") == 0);
    assert(parsed.profiles[2].kernelFeel.syncEnabled == 0u && parsed.profiles[2].kernelFeel.pmax == 6000);

    // Boolean form "enableFocusAirMouse":false also loads cleanly
    const char *legacyBoolJson =
        "{\"version\":3,\"activeProfileId\":\"drawing\",\"enableFocusAirMouse\":false,\"profiles\":[]}";
    ShengPenProfileStore parsedBool;
    assert(sheng_pen_store_parse_v3_json(legacyBoolJson, &parsedBool) == 1);
    assert(parsedBool.count == 2u && strcmp(parsedBool.activeProfileId, "drawing") == 0);

    // Malformed JSON returns 0 without corrupting destination store
    assert(sheng_pen_store_parse_v3_json("{broken", &parsedBool) == 0);
    assert(parsedBool.count == 2u && strcmp(parsedBool.activeProfileId, "drawing") == 0);
    assert(sheng_pen_store_parse_v3_json(nullptr, &parsedBool) == 0);

    // L-2: Reject non-finite JSON numbers (1e500 -> INFINITY) and unpaired surrogates,
    // while cleanly decoding valid UTF-16 surrogate pairs (e.g. \uD83D\uDD8A -> U+1F58A).
    const char *infJson =
        "{\"version\":3,\"activeProfileId\":\"tablet\",\"profiles\":["
        "{\"id\":\"tablet\",\"scrollSpeed\":1e500}]}";
    assert(sheng_pen_store_parse_v3_json(infJson, &parsedBool) == 0);

    const char *badSurrJson =
        "{\"version\":3,\"activeProfileId\":\"tablet\",\"profiles\":["
        "{\"id\":\"custom_1\",\"name\":\"Bad\\uD83D\"}]}";
    assert(sheng_pen_store_parse_v3_json(badSurrJson, &parsedBool) == 0);

    const char *badLowSurrJson =
        "{\"version\":3,\"activeProfileId\":\"tablet\",\"profiles\":["
        "{\"id\":\"custom_1\",\"name\":\"Bad\\uDD8A\"}]}";
    assert(sheng_pen_store_parse_v3_json(badLowSurrJson, &parsedBool) == 0);

    const char *emojiJson =
        "{\"version\":3,\"activeProfileId\":\"custom_1\",\"profiles\":["
        "{\"id\":\"custom_1\",\"name\":\"\\uD83D\\uDD8A Note\"}]}";
    ShengPenProfileStore parsedEmoji;
    assert(sheng_pen_store_parse_v3_json(emojiJson, &parsedEmoji) == 1);
    int eIdx = sheng_pen_store_find_index(&parsedEmoji, "custom_1");
    assert(eIdx >= 0);
    assert(strcmp(parsedEmoji.profiles[eIdx].name, "\xF0\x9F\x96\x8A Note") == 0);

    // 2. Dynamic mouse-tap helper: 0 for default Drawing Mode, 1 for Tablet Mode or HOLD_SCROLL
    assert(sheng_pen_profile_needs_mouse_tap(nullptr) == 0);
    assert(sheng_pen_profile_needs_key_tap(nullptr) == 0);

    ShengPenProfile drw, tab, custom;
    sheng_pen_profile_init_drawing(&drw);
    sheng_pen_profile_init_tablet(&tab);

    // Default Drawing Mode: ZERO mouse/pointer tap, key tap only!
    assert(sheng_pen_profile_needs_mouse_tap(&drw) == 0);
    assert(sheng_pen_profile_needs_key_tap(&drw) == 1);
    assert(sheng_pen_profile_needs_event_tap(&drw) == 1);

    // Default Tablet Mode: requires mouse tap + key tap
    assert(sheng_pen_profile_needs_mouse_tap(&tab) == 1);
    assert(sheng_pen_profile_needs_key_tap(&tab) == 1);
    assert(sheng_pen_profile_needs_event_tap(&tab) == 1);

    // Drawing Mode with button smooth scroll (SCROLL_DOWN/UP) still needs ZERO mouse tap!
    custom = drw;
    custom.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_SCROLL_DOWN;
    custom.keys[SHENG_PEN_KEY_UPPER].shortAction = SHENG_ACT_SCROLL_UP;
    assert(sheng_pen_profile_needs_mouse_tap(&custom) == 0);
    assert(sheng_pen_profile_needs_key_tap(&custom) == 1);

    // Binding HOLD_SCROLL to any short or long slot immediately requires mouse tap
    custom = drw;
    custom.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_HOLD_SCROLL;
    assert(sheng_pen_profile_needs_mouse_tap(&custom) == 1);
    custom = drw;
    custom.keys[SHENG_PEN_KEY_FOCUS].longAction = SHENG_ACT_HOLD_SCROLL;
    assert(sheng_pen_profile_needs_mouse_tap(&custom) == 1);
    // Custom parsed profile #2 (scrollMode==OFF, Lower longAction==HOLD_SCROLL) requires mouse tap
    assert(sheng_pen_profile_needs_mouse_tap(&parsed.profiles[2]) == 1);

    // HOLD_BUTTON scrollMode requires mouse tap
    custom = drw;
    custom.scrollMode = SHENG_PEN_SCROLL_HOLD_BUTTON;
    assert(sheng_pen_profile_needs_mouse_tap(&custom) == 1);

    // All keys NONE + scrollMode OFF -> neither key tap nor mouse tap (tap stopped completely!)
    custom = drw;
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        custom.keys[s].shortAction = SHENG_ACT_NONE;
        custom.keys[s].longAction  = SHENG_ACT_NONE;
    }
    assert(sheng_pen_profile_needs_mouse_tap(&custom) == 0);
    assert(sheng_pen_profile_needs_key_tap(&custom) == 0);
    assert(sheng_pen_profile_needs_event_tap(&custom) == 0);

    printf("[PASS] test_v100_legacy_json_tolerance_and_dynamic_mouse_tap\n");
}

static void test_v100_deferred_tap_reconfig_and_hold_scroll_unbind() {
    // 1. H-1 / L-1: Switching via a held key (longAction = SWITCH_PROFILE_TARGET) from a
    //    key-enabled profile into a mouse-only profile (needsKeys == 0, needsMouse == 1)
    //    MUST defer tap mask teardown/reconfiguration until the clearing KeyUp arrives,
    //    ensuring cgInterceptedActive clears cleanly and Xiaomi Magnetic Keyboard
    //    PageDown/PageUp is never hijacked or stuck.
    ShengPenProfile profA, profMouseOnly, profAllNone;
    sheng_pen_profile_init_tablet(&profA);
    profA.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_UNDO;
    profA.keys[SHENG_PEN_KEY_LOWER].longAction  = SHENG_ACT_SWITCH_PROFILE_TARGET;
    sheng_pen_copy_str(profA.keys[SHENG_PEN_KEY_LOWER].longTargetProfileId,
                       sizeof(profA.keys[SHENG_PEN_KEY_LOWER].longTargetProfileId), "mouse_only");

    sheng_pen_profile_init_tablet(&profMouseOnly);
    sheng_pen_copy_str(profMouseOnly.id, sizeof(profMouseOnly.id), "mouse_only");
    for (int s = (int)SHENG_PEN_KEY_LOWER; s < (int)SHENG_PEN_KEY_SLOTS; ++s) {
        profMouseOnly.keys[s].shortAction = SHENG_ACT_NONE;
        profMouseOnly.keys[s].longAction  = SHENG_ACT_NONE;
    }
    assert(sheng_pen_profile_needs_key_tap(&profMouseOnly) == 0);
    assert(sheng_pen_profile_needs_mouse_tap(&profMouseOnly) == 1);

    profAllNone = profMouseOnly;
    profAllNone.scrollMode = SHENG_PEN_SCROLL_OFF;
    assert(sheng_pen_profile_needs_event_tap(&profAllNone) == 0);

    ShengPenKeyCorrelator corr;
    sheng_pen_key_correlator_init(&corr);
    ShengPenKeyEngine ke;
    sheng_pen_key_engine_init(&ke);
    ShengPenKeyEngineOutput kOut;

    // Idle state: no deferral needed
    assert(sheng_pen_key_correlator_has_any_intercepted(&corr) == 0);
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 1, 1) == 0);

    // Press & hold Focus Pen Lower (0x4E) in Profile A -> long-press fires switch
    sheng_pen_key_correlator_record_hid(&corr, SHENG_PEN_KEY_LOWER, 1, 1000ull);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 1010ull) == 1);
    assert(sheng_pen_key_correlator_has_any_intercepted(&corr) == 1);
    sheng_pen_key_engine_on_down(&ke, &profA, SHENG_PEN_KEY_LOWER, 0, 1010ull, &kOut);
    const uint64_t g = kOut.timerGeneration;
    sheng_pen_key_engine_on_timer(&ke, &profA, SHENG_PEN_KEY_LOWER, g, &kOut);
    assert(kOut.cmd == SHENG_KEY_CMD_FIRE_DISCRETE && kOut.action == SHENG_ACT_SWITCH_PROFILE_TARGET);

    // Profile switches to profMouseOnly (needsKeys: 1 -> 0) while key is STILL held:
    // Tap reconfig MUST be deferred when tap is running & AX trusted!
    uint8_t cTimers = 0u, sGlide = 0u, sHold = 0u;
    sheng_pen_key_engine_reset_all(&ke, &cTimers, &sGlide, &sHold);
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 1, 1) == 1);
    // If AX permission is revoked or tap isn't running, never defer teardown!
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 1, 0) == 0);
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 0, 1) == 0);

    // Held auto-repeat is still caught by deferred key-capable tap & swallowed
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 1, 1600ull) == 1);
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 1, 1) == 1);

    // Physical KeyUp arrives -> clears cgInterceptedActive -> deferral ends immediately!
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 1700ull) == 1);
    assert(sheng_pen_key_correlator_has_any_intercepted(&corr) == 0);
    assert(sheng_pen_should_defer_tap_reconfig(&corr, 1, 1) == 0);

    // After returning to a key-enabled profile, Xiaomi Magnetic Keyboard PageDown
    // (no pen HID report) passes through cleanly on BOTH KeyDown and KeyUp!
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 1, 0, 2000ull) == 0);
    assert(sheng_pen_key_correlator_match_cg_event(&corr, SHENG_PEN_KEY_LOWER, 0, 0, 2050ull) == 0);

    // 2. M-1: In-place HOLD_SCROLL unbinding triggers balanced scroll reset even when
    //    profileSwitched == 0 and scrollMode is unchanged (both OFF and TOUCH_DRAG).
    ShengPenProfile pPrev, pNext;
    sheng_pen_profile_init_drawing(&pPrev); // scrollMode == OFF
    pPrev.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_HOLD_SCROLL;
    pNext = pPrev;
    // Unrelated edit (speed tweak) -> does NOT require scroll reset
    pNext.scrollSpeed = 1.6;
    assert(sheng_pen_profile_update_needs_scroll_reset(&pPrev, &pNext, 0) == 0);
    // Unbind HOLD_SCROLL in-place while scrollMode stays OFF -> MUST reset scroll & tap!
    pNext.keys[SHENG_PEN_KEY_LOWER].shortAction = SHENG_ACT_UNDO;
    assert(sheng_pen_profile_needs_mouse_tap(&pPrev) == 1);
    assert(sheng_pen_profile_needs_mouse_tap(&pNext) == 0);
    assert(sheng_pen_profile_update_needs_scroll_reset(&pPrev, &pNext, 0) == 1);

    // Simulate active HOLD_SCROLL hover scroll -> cancel_all emits balanced ENDED (0)
    ShengPenScrollEngine se;
    sheng_pen_scroll_engine_init(&se);
    ShengPenScrollOutput sOut;
    sheng_pen_scroll_on_move(&se, &pPrev, 400.0, 400.0, 3000ull, 0, 1, &sOut);
    sheng_pen_scroll_on_move(&se, &pPrev, 400.0, 380.0, 3016ull, 0, 1, &sOut);
    assert(se.state == SHENG_SCROLL_STATE_SCROLLING && se.scrollPhaseOpen == 1u);
    sheng_pen_scroll_on_cancel_all(&se, &sOut);
    assert(sOut.emitScroll == 1u && sOut.scrollDx == 0 && sOut.scrollDy == 0);
    assert(sOut.scrollPhase == SHENG_SCROLL_PHASE_ENDED && se.state == SHENG_SCROLL_STATE_IDLE);
    assert(se.scrollPhaseOpen == 0u && se.holdHoverMode == 0u);

    // Unbind HOLD_SCROLL in-place under TOUCH_DRAG (needs_mouse_tap stays 1, hold_scroll 1->0) -> MUST reset!
    sheng_pen_profile_init_tablet(&pPrev);
    pPrev.keys[SHENG_PEN_KEY_UPPER].longAction = SHENG_ACT_HOLD_SCROLL;
    pNext = pPrev;
    pNext.keys[SHENG_PEN_KEY_UPPER].longAction = SHENG_ACT_NONE;
    assert(sheng_pen_profile_needs_mouse_tap(&pPrev) == 1 && sheng_pen_profile_needs_mouse_tap(&pNext) == 1);
    assert(sheng_pen_profile_update_needs_scroll_reset(&pPrev, &pNext, 0) == 1);

    // Profile switch always requires scroll reset
    assert(sheng_pen_profile_update_needs_scroll_reset(&pNext, &pNext, 1) == 1);

    printf("[PASS] test_v100_deferred_tap_reconfig_and_hold_scroll_unbind\n");
}

static void test_language_resolution() {
    struct Case {
        const char *tags[3];
        ShengPenLanguage expected;
    };
    const Case cases[] = {
        {{"zh-Hans-CN"}, SPSimplifiedChinese}, {{"zh-Hant-TW"}, SPSimplifiedChinese},
        {{"zh-CN"}, SPSimplifiedChinese}, {{"zh"}, SPSimplifiedChinese},
        {{"zh_CN"}, SPSimplifiedChinese}, {{"ZH_hAnt_HK"}, SPSimplifiedChinese},
        {{"en-US", "zh"}, SPEnglish}, {{"en-GB", "zh"}, SPEnglish},
        {{"En_gb", "zh"}, SPEnglish}, {{"ja-JP"}, SPEnglish},
        {{"ja-JP", "zh-Hans-CN"}, SPSimplifiedChinese},
        {{"ja-JP", "zh-Hans-CN", "en-US"}, SPSimplifiedChinese},
        {{"fr-FR", "en-GB", "zh-CN"}, SPEnglish}, {{"fr-FR"}, SPEnglish},
        {{"", nullptr, "Zh"}, SPSimplifiedChinese}, {{"z", "zhx", "en"}, SPEnglish},
        {{"eng", "zh"}, SPSimplifiedChinese}, {{nullptr}, SPEnglish}
    };
    for (const Case &c : cases) {
        assert(sheng_pen_resolve_language(nullptr, c.tags, 3) == c.expected);
    }
    const char *zh[] = {"zh"};
    assert(sheng_pen_resolve_language(nullptr, zh, 0) == SPEnglish);
    assert(sheng_pen_resolve_language(nullptr, nullptr, 0) == SPEnglish);
    assert(sheng_pen_resolve_language(nullptr, nullptr, 5) == SPEnglish);
    printf("[PASS] test_language_resolution\n");
}

static void test_language_preference_round_trip() {
    const char *zh[] = {"zh-Hans"};
    const char *en[] = {"en"};
    assert(sheng_pen_resolve_language(nullptr, zh, 1) == SPSimplifiedChinese);
    // Model a restart using only the string stored in the separate defaults key.
    std::string saved = sheng_pen_language_tag(SPEnglish);
    assert(saved == "en" && sheng_pen_resolve_language(saved.c_str(), zh, 1) == SPEnglish);
    saved = sheng_pen_language_tag(SPSimplifiedChinese);
    assert(saved == "zh-Hans" && sheng_pen_resolve_language(saved.c_str(), en, 1) == SPSimplifiedChinese);
    for (const char *bad : {"", "en-US", "EN", "zh-Hant", "zh", "zh-Hans ", "unknown", "\xff"}) {
        assert(sheng_pen_resolve_language(bad, zh, 1) == SPSimplifiedChinese);
        assert(sheng_pen_resolve_language(bad, en, 1) == SPEnglish);
        assert(sheng_pen_resolve_language(bad, nullptr, 0) == SPEnglish);
    }
    printf("[PASS] test_language_preference_round_trip\n");
}

static void test_language_upgrade_v100() {
    const char *json = R"({
        "version":3,"activeProfileId":"custom_7","profiles":[
          {"id":"tablet","name":"平板模式","longPressMs":510,"scrollSpeed":2.4},
          {"id":"drawing","name":"绘图模式","bypassBundles":"example.art"},
          {"id":"custom_7","name":"Art 🖊","scrollMode":1,"naturalScroll":false,
           "momentumEnabled":false,"dragThresholdPx":17,
           "keys":[{"slot":1,"shortAction":2,"shortTargetProfileId":"drawing","longAction":7},
                   {"slot":2,"shortAction":12,"longAction":2,"longTargetProfileId":"tablet"},
                   {"slot":3,"shortAction":1,"longAction":11}],
           "kernelFeel":{"syncEnabled":false,"hoverMove":1,"liftDrop":36,"tapSlop":82,"pmax":6000}}
        ]})";
    ShengPenProfileStore store;
    assert(sheng_pen_store_parse_v3_json(json, &store));
    unsigned char before[sizeof(store)];
    memcpy(before, &store, sizeof(store));
    const char *system[] = {"zh-Hant"};
    for (const char *saved : {static_cast<const char *>(nullptr), "en", "zh-Hans", "bad"}) {
        auto lang = sheng_pen_resolve_language(saved, system, 1);
        assert(lang == (saved && strcmp(saved, "en") == 0 ? SPEnglish : SPSimplifiedChinese));
        assert(store.count == 3 && store.version == 3 && strcmp(store.activeProfileId, "custom_7") == 0);
        assert(strcmp(sheng_pen_display_name(&store.profiles[0], lang), lang == SPEnglish ? "Tablet" : "平板模式") == 0);
        assert(store.profiles[0].longPressMs == 510 && store.profiles[0].scrollSpeed == 2.4);
        assert(strcmp(store.profiles[1].bypassBundles, "example.art") == 0);
        const auto *p = sheng_pen_store_active_profile(&store);
        assert(p && strcmp(sheng_pen_display_name(p, lang), "Art 🖊") == 0);
        assert(p->scrollMode == SHENG_PEN_SCROLL_HOLD_BUTTON && !p->naturalScroll && !p->momentumEnabled);
        assert(p->dragThresholdPx == 17);
        assert(p->keys[1].shortAction == SHENG_ACT_SWITCH_PROFILE_TARGET && p->keys[1].longAction == SHENG_ACT_SCREENSHOT);
        assert(strcmp(p->keys[1].shortTargetProfileId, "drawing") == 0);
        assert(p->keys[2].shortAction == SHENG_ACT_COPY && p->keys[2].longAction == SHENG_ACT_SWITCH_PROFILE_TARGET);
        assert(strcmp(p->keys[2].longTargetProfileId, "tablet") == 0);
        assert(p->keys[3].shortAction == SHENG_ACT_SWITCH_PROFILE_NEXT && p->keys[3].longAction == SHENG_ACT_RIGHT_CLICK);
        const auto &kf = p->kernelFeel;
        assert(!kf.syncEnabled && kf.hoverMove && kf.liftDrop == 36 && kf.tapSlop == 82 && kf.pmax == 6000);
        assert(memcmp(&store, before, sizeof(store)) == 0);
    }
    printf("[PASS] test_language_upgrade_v100\n");
}

static void test_localized_profile_names() {
    ShengPenProfileStore store;
    sheng_pen_store_init_default(&store);
    auto &tablet = store.profiles[0];
    auto &drawing = store.profiles[1];
    for (const char *name : {"平板模式", "Tablet", "Tablet Mode", ""}) {
        sheng_pen_copy_str(tablet.name, sizeof(tablet.name), name);
        assert(strcmp(sheng_pen_display_name(&tablet, SPEnglish), "Tablet") == 0);
        assert(strcmp(sheng_pen_display_name(&tablet, SPSimplifiedChinese), "平板模式") == 0);
    }
    for (const char *name : {"绘图模式", "Drawing", "Drawing Mode", ""}) {
        sheng_pen_copy_str(drawing.name, sizeof(drawing.name), name);
        assert(strcmp(sheng_pen_display_name(&drawing, SPEnglish), "Drawing") == 0);
        assert(strcmp(sheng_pen_display_name(&drawing, SPSimplifiedChinese), "绘图模式") == 0);
    }
    sheng_pen_copy_str(tablet.name, sizeof(tablet.name), "Art 100% %@");
    sheng_pen_copy_str(drawing.name, sizeof(drawing.name), "Tablet");
    assert(sheng_pen_store_add_custom(&store, "tablet", "平板模式", nullptr, 0) == 2);
    assert(sheng_pen_store_add_custom(&store, "drawing", "Drawing", nullptr, 0) == 3);
    for (auto lang : {SPEnglish, SPSimplifiedChinese}) {
        assert(strcmp(sheng_pen_display_name(&tablet, lang), "Art 100% %@") == 0);
        assert(strcmp(sheng_pen_display_name(&drawing, lang), "Tablet") == 0);
        assert(strcmp(sheng_pen_display_name(&store.profiles[2], lang), "平板模式") == 0);
        assert(strcmp(sheng_pen_display_name(&store.profiles[3], lang), "Drawing") == 0);
    }
    printf("[PASS] test_localized_profile_names\n");
}

// Match complete tokens in order, including width, precision, length and %%.
// Reject unrecognized conversions even when both translations have the same typo.
static std::string format_signature(const char *s) {
    std::string result;
    while ((s = strchr(s, '%')) != nullptr) {
        const char *start = s++;
        if (*s != '%') {
            s += strspn(s, "-+ #0");
            s += strspn(s, "0123456789");
            if (*s == '.') {
                ++s;
                s += strspn(s, "0123456789");
            }
            if (strncmp(s, "ll", 2) == 0 || strncmp(s, "hh", 2) == 0) s += 2;
            else if (*s && strchr("hljztL", *s)) ++s;
            assert(*s && strchr("@diuoxXfFeEgGaAcs", *s));
        }
        result.append(start, ++s);
    }
    return result;
}

static void test_localization_catalog() {
    assert(format_signature("%s %d %@ %.1f %llu %%") == "%s%d%@%.1f%llu%%");
    int formatted = 0;
    for (int i = 0; i < SPStringCount; ++i) {
        auto key = static_cast<ShengPenString>(i);
        const char *en = sheng_pen_text(key, SPEnglish);
        const char *zh = sheng_pen_text(key, SPSimplifiedChinese);
        assert(en && *en && isValidUtf8(en));
        assert(zh && *zh && isValidUtf8(zh));
        auto signature = format_signature(en);
        assert(signature == format_signature(zh));
        if (!signature.empty()) ++formatted;
    }
    printf("[PASS] test_localization_catalog (%d bilingual keys, %d format pairs)\n", SPStringCount, formatted);
}

int main() {
    test_language_resolution();
    test_language_preference_round_trip();
    test_language_upgrade_v100();
    test_localized_profile_names();
    test_localization_catalog();
    test_mac_codec();
    test_kernel_diag_parser();
    test_active_low_hall_hardware_states();
    test_status_priority_and_battery_resolver();
    test_auto_pair_debounce_and_backoff();
    test_low_battery_hysteresis();
    test_v3_profile_store_crud_and_limits();
    test_v3_profile_v2_migration();
    test_v3_unified_3key_short_long_press();
    test_settings_key_correlator_and_keyboard_isolation();
    test_settings_drag_bypass_classifier();
    test_settings_scroll_tap_vs_drag_and_direction();
    test_scroll_phases_inertia_b22_and_velocity();
    test_v3_button_scroll_glide_impulse_and_hold();
    test_v3_sysctl_allowlist_and_diff_batch();
    test_v3_h1_utf8_truncation_safety();
    test_v3_h2_0ms_profile_switch_preserves_correlator_and_b21();
    test_v3_m2_sysctl_coalescer_rapid_switch_convergence();
    test_v3_l1_simultaneous_2button_glide_direction_match();
    test_v301_button_glide_quick_tap_and_momentum_phases();
    test_v301_button_glide_low_speed_non_inversion();
    test_v301_defaults_and_sysctl_bounds();
    test_v301_proximity_leave_and_b22_stray_move_guard();
    test_v301_button_glide_phase_balance_fuzz();
    test_v100_discrete_vs_continuous_long_none_behavior();
    test_v100_legacy_json_tolerance_and_dynamic_mouse_tap();
    test_v100_deferred_tap_reconfig_and_hold_scroll_unbind();
    printf("ALL SHENG PEN DOCK + SETTINGS CORE TESTS PASSED (32/32)\n");
    return 0;
}
