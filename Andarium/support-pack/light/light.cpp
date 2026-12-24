// SPDX-License-Identifier: GPL-2.0-or-later

// The lights HAL (android.hardware.light.ILights, version 2) of a machine
// without a single light. build.sh makes the program beside it.
//
// Android runs without this HAL. HyperOS 4 does not: its lights service takes
// light 4, the notifications', out of the HAL's list while the system server
// starts and does not check that there is one, so the system server ends there
// at every start. It looks a light up by its id where Android goes by the type
// (LightType.aidl), so each id here is the type. Setting a light does nothing.

#include <android/binder_ibinder.h>
#include <android/binder_parcel.h>
#include <android/binder_status.h>

#include <cstdint>
#include <initializer_list>

// The part of libbinder_ndk that is for the platform and its vendors (LLNDK),
// which the NDK's headers leave out.
extern "C" {
void AIBinder_markVintfStability(AIBinder* binder);
binder_exception_t AServiceManager_addService(AIBinder* binder, const char* instance);
bool ABinderProcess_setThreadPoolMaxThreadCount(std::uint32_t count);
void ABinderProcess_joinThreadPool();
}

namespace {

constexpr transaction_code_t set_light_state = FIRST_CALL_TRANSACTION;
constexpr transaction_code_t get_lights = FIRST_CALL_TRANSACTION + 1;
constexpr transaction_code_t get_interface_version = FIRST_CALL_TRANSACTION + 16777214;
constexpr std::int32_t interface_version = 2;
// BACKLIGHT to WIFI.
constexpr std::int32_t light_types = 8;

void* on_create(void* arguments) { return arguments; }

void on_destroy(void*) {}

binder_status_t write_ok(AParcel* out) {
    AStatus* const ok = AStatus_newOk();
    const binder_status_t status = AParcel_writeStatusHeader(out, ok);
    AStatus_delete(ok);
    return status;
}

binder_status_t write_light(AParcel* out, std::int32_t type) {
    constexpr std::int32_t size = 4 * sizeof(std::int32_t);
    // Not null; then the parcelable: its size, id, ordinal and type.
    for (const std::int32_t word : {1, size, type, 0}) {
        if (const binder_status_t status = AParcel_writeInt32(out, word); status != STATUS_OK) return status;
    }
    return AParcel_writeByte(out, static_cast<std::int8_t>(type));
}

binder_status_t on_transact(AIBinder*, transaction_code_t code, const AParcel*, AParcel* out) {
    if (code != set_light_state && code != get_lights && code != get_interface_version) {
        return STATUS_UNKNOWN_TRANSACTION;
    }
    binder_status_t status = write_ok(out);
    if (status != STATUS_OK || code == set_light_state) return status;
    if (code == get_interface_version) return AParcel_writeInt32(out, interface_version);
    status = AParcel_writeInt32(out, light_types);
    for (std::int32_t type = 0; status == STATUS_OK && type < light_types; ++type) status = write_light(out, type);
    return status;
}

}  // namespace

int main() {
    constexpr const char* instance = "android.hardware.light.ILights/default";
    const AIBinder_Class* const lights =
        AIBinder_Class_define("android.hardware.light.ILights", on_create, on_destroy, on_transact);
    AIBinder* const binder = lights != nullptr ? AIBinder_new(lights, nullptr) : nullptr;
    if (binder == nullptr) return 1;
    AIBinder_markVintfStability(binder);
    ABinderProcess_setThreadPoolMaxThreadCount(0);
    if (AServiceManager_addService(binder, instance) != EX_NONE) return 1;
    ABinderProcess_joinThreadPool();
    return 1;
}
