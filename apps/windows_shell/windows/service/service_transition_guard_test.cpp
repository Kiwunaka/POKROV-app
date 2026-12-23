#include <winsock2.h>
#include <windows.h>
#include <fwpmu.h>
#include <iphlpapi.h>
#include <sddl.h>

#include "service_transition_guard.h"

#include <array>
#include <iostream>
#include <memory>
#include <string>
#include <vector>

namespace {
using pokrov::service::TransitionGuardState;

struct StoredPolicy {
  TransitionGuardState state = TransitionGuardState::kOff;
  int installs = 0;
  int removes = 0;
  bool read_fails = false;
  bool install_fails = false;
  bool priority_conflict = false;
  bool permit_fails = false;
  bool tunnel_permitted = false;
  bool llmnr_blocked = false;
  bool read_fails_after_install = false;
};

class FakeBackend final : public pokrov::service::TransitionGuardBackend {
 public:
  explicit FakeBackend(StoredPolicy& policy) : policy_(policy) {}
  ~FakeBackend() override { policy_.tunnel_permitted = false; }
  std::string Read(TransitionGuardState* state) override {
    *state = policy_.state;
    return policy_.read_fails ? "read_failed" : "";
  }
  std::string Install() override {
    ++policy_.installs;
    if (policy_.priority_conflict) return "transition_guard_not_verified";
    if (policy_.install_fails) return "install_failed";
    policy_.state = TransitionGuardState::kArmed;
    policy_.read_fails = policy_.read_fails_after_install;
    return {};
  }
  std::string PermitTunnel(const std::vector<std::string>&) override {
    if (policy_.permit_fails) return "permit_failed";
    policy_.tunnel_permitted = true;
    return {};
  }
  pokrov::service::TransitionGuardFailure LastFailure() const override {
    if (policy_.priority_conflict) return {pokrov::service::TransitionGuardStage::kPriorityConflict, 0};
    return {};
  }
  std::string BlockTunnel() override {
    policy_.tunnel_permitted = false;
    return {};
  }
  std::string SetLlmnrBlock(bool enabled) override {
    policy_.llmnr_blocked = enabled;
    return {};
  }
  std::string Remove() override {
    ++policy_.removes;
    policy_.state = TransitionGuardState::kOff;
    policy_.llmnr_blocked = false;
    return {};
  }
 private:
  StoredPolicy& policy_;
};
}  // namespace

int main() {
  using namespace pokrov::service;
  int failures = 0;
  const auto expect = [&](bool value, const char* message) {
    if (!value) { std::cerr << message << '\n'; ++failures; }
  };
  const auto create = [](StoredPolicy& policy) {
    return CreateTransitionGuardForTesting(std::make_unique<FakeBackend>(policy));
  };

  {
    StoredPolicy blocked_start;
    blocked_start.priority_conflict = true;
    auto guard = create(blocked_start);
    expect(!guard->Start().empty() && !guard->IsArmed() && blocked_start.removes == 0,
           "priority conflict on first connect must leave the network open");
    blocked_start.state = TransitionGuardState::kIncomplete;
    expect(!guard->Start().empty() && guard->IsArmed() && blocked_start.removes == 0,
           "an aborted repair must not drop an existing guard");
  }
  StoredPolicy persisted;
  {
    auto guard = create(persisted);
    expect(!guard->IsArmed(), "clean startup is off");
    expect(guard->Start().empty() && guard->IsArmed(), "arm before Core stop");
    expect(guard->SetLlmnrBlock(true).empty() && persisted.llmnr_blocked,
           "ordinary protection enables the LLMNR policy");
    expect(guard->Start().empty() && persisted.installs == 1, "arm is idempotent");
    expect(guard->Finish().empty() && !guard->IsArmed() && persisted.tunnel_permitted &&
               persisted.state == TransitionGuardState::kArmed,
           "verification permits the tunnel while keeping the persistent block");
  }
  expect(persisted.state == TransitionGuardState::kArmed && persisted.removes == 0 &&
             !persisted.tunnel_permitted && persisted.llmnr_blocked,
         "destruction/crash must retain persisted block");
  {
    auto restarted = create(persisted);
    expect(restarted->IsArmed() && persisted.removes == 0,
           "restart adopts block without clearing it");
    persisted.permit_fails = true;
    expect(!restarted->Finish().empty() && restarted->IsArmed(),
           "failed finish stays armed");
    persisted.permit_fails = false;
    expect(restarted->Finish().empty() && restarted->Start().empty() &&
               !persisted.tunnel_permitted && restarted->IsArmed(),
           "replacement closes the old permit before stopping the tunnel");
    expect(restarted->ExplicitOff().empty() && !restarted->IsArmed() &&
               !persisted.llmnr_blocked,
           "explicit off recovers persisted policy");
  }
  {
    StoredPolicy partial;
    partial.state = TransitionGuardState::kIncomplete;
    auto guard = create(partial);
    expect(guard->IsArmed() && partial.removes == 0, "partial startup requires action");
    partial.install_fails = true;
    expect(!guard->Start().empty() && guard->IsArmed(), "failed repair stays blocked");
    partial.install_fails = false;
    partial.read_fails_after_install = true;
    expect(!guard->Start().empty() && guard->IsArmed(),
           "install without readback cannot authorize Core stop");
    partial.read_fails = false;
    expect(guard->Start().empty(), "explicit retry verifies existing policy");
    expect(guard->Finish().empty() && !guard->IsArmed(), "verified replacement permits the TUN");
  }
  {
    StoredPolicy unknown;
    unknown.read_fails = true;
    auto guard = create(unknown);
    expect(guard->IsArmed() && !guard->Start().empty() && unknown.installs == 0,
           "unknown startup cannot be reported unprotected/ready");
  }

#ifdef _DEBUG
  unsigned directions = 0;
  expect(VisitLanPermitForTesting("192.168.3.0/24", [&](const FWPM_FILTER0& filter) {
    const auto* c = filter.filterCondition;
    expect(filter.layerKey == (directions++ == 0 ? FWPM_LAYER_ALE_AUTH_CONNECT_V4 :
           FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4) &&
           filter.action.type == FWP_ACTION_PERMIT && filter.numFilterConditions == 2 &&
           c[0].fieldKey == FWPM_CONDITION_IP_REMOTE_ADDRESS &&
           c[0].conditionValue.v4AddrMask->addr == 0xc0a80300 &&
           c[0].conditionValue.v4AddrMask->mask == 0xffffff00 &&
           c[1].fieldKey == FWPM_CONDITION_IP_REMOTE_PORT &&
           c[1].matchType == FWP_MATCH_NOT_EQUAL && c[1].conditionValue.uint16 == 53,
           "selected LAN allows both directions except remote DNS");
  }), "private IPv4 LAN accepted");
  expect(directions == 2, "both IPv4 directions");
  expect(VisitLanPermitForTesting("224.0.0.251/32", [&](const FWPM_FILTER0& filter) {
    expect(filter.layerKey == FWPM_LAYER_ALE_AUTH_CONNECT_V4, "mDNS destination only");
  }), "mDNS accepted");
  directions = 0;
  expect(VisitLanPermitForTesting("fd12::/64", [&](const FWPM_FILTER0& filter) {
    expect(filter.layerKey == (directions++ == 0 ? FWPM_LAYER_ALE_AUTH_CONNECT_V6 :
           FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V6) &&
           filter.filterCondition[0].conditionValue.v6AddrMask->prefixLength == 64,
           "ULA scope preserved");
  }), "ULA accepted");
  expect(directions == 2, "both IPv6 directions");
  for (const auto* invalid : {"224.0.0.0/4", "ff02::/16", "192.168.0.0/15", "8.8.8.8/32", "fc00::/6", "::/0"})
    expect(!VisitLanPermitForTesting(invalid, [](const FWPM_FILTER0&) {}), "no public LAN bypass");
  unsigned llmnr_layers = 0;
  VisitLlmnrFiltersForTesting([&](const FWPM_FILTER0& filter) {
    const bool v4 = filter.layerKey == FWPM_LAYER_OUTBOUND_TRANSPORT_V4;
    const bool v6 = filter.layerKey == FWPM_LAYER_OUTBOUND_TRANSPORT_V6;
    const bool boot = filter.flags == FWPM_FILTER_FLAG_BOOTTIME;
    const bool persistent = filter.flags == FWPM_FILTER_FLAG_PERSISTENT;
    expect((v4 || v6) && (boot || persistent), "LLMNR needs boot and active transport filters");
    if (v4 || v6) llmnr_layers |= 1u << ((boot ? 2 : 0) + (v6 ? 1 : 0));
    expect(filter.action.type == FWP_ACTION_BLOCK && filter.numFilterConditions == 1 &&
               filter.filterCondition[0].fieldKey == FWPM_CONDITION_IP_REMOTE_PORT &&
               filter.filterCondition[0].matchType == FWP_MATCH_EQUAL &&
               filter.filterCondition[0].conditionValue.type == FWP_UINT16 &&
               filter.filterCondition[0].conditionValue.uint16 == 5355,
           "LLMNR protection must only block outbound port 5355");
  });
  expect(llmnr_layers == 15, "a boot or persistent LLMNR filter is missing");

  // Actual VM readback changed from 65534 to 65515 with twenty higher
  // WinDivert sublayers, none containing filters at our protected ALE layers.
  FWPM_SUBLAYER0 persisted_layer{};
  persisted_layer.flags = FWPM_SUBLAYER_FLAG_PERSISTENT;
  persisted_layer.weight = 65515;
  expect(TransitionGuardSubLayerMatchesForTesting(persisted_layer),
         "normalized priority does not invalidate an intact persistent sublayer");
  persisted_layer.flags = 0;
  expect(!TransitionGuardSubLayerMatchesForTesting(persisted_layer),
         "priority verification cannot accept a nonpersistent sublayer");
  FWPM_FILTER0 competing{};
  competing.layerKey = FWPM_LAYER_ALE_AUTH_CONNECT_V4;
  competing.action.type = FWP_ACTION_PERMIT;
  expect(!TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515),
         "higher soft permit remains overridable by the guard block");
  competing.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT;
  expect(TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515) &&
             TransitionGuardFilterCanOverrideForTesting(competing, 65515, 65515),
         "higher or equal hard permit must reject normalized priority");
  expect(!TransitionGuardFilterCanOverrideForTesting(competing, 65514, 65515),
         "lower hard permit cannot override the guard block");
  competing.flags |= FWPM_FILTER_FLAG_DISABLED;
  expect(!TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515),
         "disabled hard permit is not an arbitration conflict");
  competing.flags = 0;
  for (const auto action : {FWP_ACTION_CALLOUT_TERMINATING, FWP_ACTION_CALLOUT_UNKNOWN}) {
    competing.action.type = action;
    expect(TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515) &&
               TransitionGuardFilterCanOverrideForTesting(competing, 65515, 65515),
           "higher or equal permitting callout must reject normalized priority");
  }
  competing.layerKey = FWPM_LAYER_OUTBOUND_IPPACKET_V4;
  expect(!TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515),
         "a WinDivert network-layer filter does not compete in protected ALE");
  competing.layerKey = FWPM_LAYER_ALE_AUTH_CONNECT_V4;
  competing.action.type = FWP_ACTION_CALLOUT_INSPECTION;
  expect(!TransitionGuardFilterCanOverrideForTesting(competing, 65535, 65515),
         "inspection-only callout cannot return a permit");
  // Inspect actual policy definitions; this NEVER opens a WFP engine or calls
  // add/delete. Existing-flow enforcement itself is a separate opt-in VM gate.
  const std::array<const GUID*, 4> layers = {
      &FWPM_LAYER_ALE_AUTH_CONNECT_V4, &FWPM_LAYER_ALE_AUTH_CONNECT_V6,
      &FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V4, &FWPM_LAYER_ALE_AUTH_RECV_ACCEPT_V6};
  size_t index = 0;
  const auto error = VisitTransitionGuardFiltersForTesting([&](const FWPM_FILTER0& f) {
    if (index >= 8) {
      const bool loopback = index < 12;
      const auto layer = (index - 8) % layers.size();
      expect(f.layerKey == *layers[layer] && f.action.type == FWP_ACTION_PERMIT &&
                 f.flags == FWPM_FILTER_FLAG_PERSISTENT &&
                 TransitionGuardFilterMatchesForTesting(f, f),
             "verified network maintenance permit");
      const auto* conditions = f.filterCondition;
      if (loopback) {
        expect(f.numFilterConditions == 1 && conditions[0].fieldKey == FWPM_CONDITION_FLAGS &&
                   conditions[0].matchType == FWP_MATCH_FLAGS_ALL_SET &&
                   conditions[0].conditionValue.uint32 == FWP_CONDITION_FLAG_IS_LOOPBACK,
               "permit only local loopback");
      } else {
        expect(f.numFilterConditions == 4 &&
                   conditions[0].fieldKey == FWPM_CONDITION_IP_PROTOCOL &&
                   conditions[0].conditionValue.uint8 == IPPROTO_UDP &&
                   conditions[1].fieldKey == FWPM_CONDITION_IP_LOCAL_PORT &&
                   conditions[1].conditionValue.uint16 == (layer % 2 == 0 ? 68 : 546) &&
                   conditions[2].fieldKey == FWPM_CONDITION_IP_REMOTE_PORT &&
                   conditions[2].conditionValue.uint16 == (layer % 2 == 0 ? 67 : 547) &&
                   conditions[3].fieldKey == FWPM_CONDITION_ALE_USER_ID &&
                   conditions[3].conditionValue.type == FWP_SECURITY_DESCRIPTOR_TYPE,
               "DHCP permit matches the port pair and system service identities");
      }
      ++index;
      return;
    }
    const bool permit = index % 2 == 0;
    expect(f.layerKey == *layers[index / 2], "both ALE directions and IP families");
    expect(f.flags == FWPM_FILTER_FLAG_PERSISTENT && f.providerKey == nullptr,
           "persistent, no dynamic/disabled-provider dependency");
    expect(f.action.type == static_cast<FWP_ACTION_TYPE>(
               permit ? FWP_ACTION_PERMIT : FWP_ACTION_BLOCK),
           "service exception precedes default block");
    auto readback = f;
    if (permit) readback.flags |= FWPM_FILTER_FLAG_INDEXED;
    expect(TransitionGuardFilterMatchesForTesting(readback, f),
           "accept actual BFE indexed permit/unmodified block");
    readback.flags |= FWPM_FILTER_FLAG_DISABLED;
    expect(!TransitionGuardFilterMatchesForTesting(readback, f),
           "indexed must not hide a disabled filter");
    readback.flags = f.flags | FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT;
    expect(!TransitionGuardFilterMatchesForTesting(readback, f),
           "reject changed filter arbitration");
    if (permit) {
      expect(f.numFilterConditions == 2, "no broad DNS/system/loopback exception");
      const auto& app = f.filterCondition[0];
      const auto& user = f.filterCondition[1];
      expect(app.fieldKey == FWPM_CONDITION_ALE_APP_ID &&
                 app.matchType == FWP_MATCH_EQUAL &&
                 app.conditionValue.type == FWP_BYTE_BLOB_TYPE &&
                 app.conditionValue.byteBlob->size > 0,
             "allow exact executable identity");
      expect(user.fieldKey == FWPM_CONDITION_ALE_USER_ID &&
                 user.matchType == FWP_MATCH_EQUAL &&
                 user.conditionValue.type == FWP_SECURITY_DESCRIPTOR_TYPE,
             "allow only System identity on that executable");
      BOOL present = FALSE, defaulted = FALSE;
      PACL acl = nullptr;
      auto sd = reinterpret_cast<PSECURITY_DESCRIPTOR>(user.conditionValue.sd->data);
      expect(::GetSecurityDescriptorDacl(sd, &present, &acl, &defaulted) &&
                 present && acl && acl->AceCount == 1, "one identity ACE");
      void* raw_ace = nullptr;
      expect(acl && ::GetAce(acl, 0, &raw_ace), "System ACE readable");
      if (raw_ace) {
        const auto* ace = static_cast<ACCESS_ALLOWED_ACE*>(raw_ace);
        expect(ace->Header.AceType == ACCESS_ALLOWED_ACE_TYPE && ace->Mask == 1 &&
                   ::IsWellKnownSid(const_cast<DWORD*>(&ace->SidStart), WinLocalSystemSid),
               "System SID is sole exception");
      }
      if (index == 0) {
        auto core_permit = f;
        core_permit.subLayerKey = {};
        core_permit.flags = FWPM_FILTER_FLAG_CLEAR_ACTION_RIGHT;
        std::array<FWPM_FILTER_CONDITION0, 2> conditions{user, app};
        core_permit.filterCondition = conditions.data();
        expect(!TransitionGuardFilterCanOverrideForTesting(core_permit, 65535, 65534),
               "higher hard permit for the same service and System identity is already allowed");
        core_permit.numFilterConditions = 1;
        core_permit.filterCondition = &conditions[1];
        expect(TransitionGuardFilterCanOverrideForTesting(core_permit, 65535, 65534),
               "APP_ID-only Core permit still overrides the guard");
        core_permit.numFilterConditions = 2;
        core_permit.filterCondition = conditions.data();
        std::vector<UINT8> other_app(app.conditionValue.byteBlob->data,
                                    app.conditionValue.byteBlob->data + app.conditionValue.byteBlob->size);
        other_app[0] ^= 1;
        FWP_BYTE_BLOB other_app_blob{static_cast<UINT32>(other_app.size()), other_app.data()};
        conditions[1].conditionValue.byteBlob = &other_app_blob;
        expect(TransitionGuardFilterCanOverrideForTesting(core_permit, 65535, 65534),
               "another executable cannot use the System exception");
        conditions[1] = app;
        PSECURITY_DESCRIPTOR other_sd = nullptr;
        ULONG other_sd_size = 0;
        const bool other_sd_ready = ::ConvertStringSecurityDescriptorToSecurityDescriptorW(
            L"D:(A;;CC;;;WD)", SDDL_REVISION_1, &other_sd, &other_sd_size) != FALSE;
        expect(other_sd_ready, "different SID fixture builds");
        if (other_sd_ready) {
          FWP_BYTE_BLOB other_user_blob{other_sd_size, static_cast<UINT8*>(other_sd)};
          conditions[0].conditionValue.sd = &other_user_blob;
          expect(TransitionGuardFilterCanOverrideForTesting(core_permit, 65535, 65534),
                 "the same executable under another identity is not already allowed");
          conditions[0] = user;
          ::LocalFree(other_sd);
        }
        core_permit.action.type = FWP_ACTION_CALLOUT_TERMINATING;
        expect(TransitionGuardFilterCanOverrideForTesting(core_permit, 65535, 65534),
               "matching identities cannot authorize an unknown callout permit");
      }
    } else {
      expect(f.numFilterConditions == 0, "block covers existing/new TCP/UDP, including DNS");
    }
    ++index;
  });
  expect(error.empty() && index == 16, "actual policy builds read-only");

  // Observed Flowseal failure: the guard blocked injected control packets at
  // ALE_AUTH_CONNECT_V4. Inspect the actual temporary exception without
  // changing host WFP policy; no app-wide or destination-wide permit is valid.
  WSADATA winsock{};
  const bool winsock_ready = ::WSAStartup(MAKEWORD(2, 2), &winsock) == 0;
  const SOCKET control = winsock_ready ? ::socket(AF_INET, SOCK_STREAM, IPPROTO_TCP) : INVALID_SOCKET;
  sockaddr_in bound{};
  bound.sin_family = AF_INET;
  bound.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
  const BOOL exclusive = TRUE;
  int bound_size = sizeof(bound);
  const bool bound_ready = control != INVALID_SOCKET &&
      ::setsockopt(control, SOL_SOCKET, SO_EXCLUSIVEADDRUSE,
          reinterpret_cast<const char*>(&exclusive), sizeof(exclusive)) == 0 &&
      ::bind(control, reinterpret_cast<const sockaddr*>(&bound), sizeof(bound)) == 0 &&
      ::getsockname(control, reinterpret_cast<sockaddr*>(&bound), &bound_size) == 0;
  expect(bound_ready && bound.sin_port != 0, "control fixture could not reserve an exclusive ephemeral port");
  sockaddr_in peer{};
  int peer_size = sizeof(peer);
  expect(!bound_ready || ::getpeername(control, reinterpret_cast<sockaddr*>(&peer), &peer_size) == SOCKET_ERROR,
         "pre-connect fixture unexpectedly has a peer");
  const bool inspected = bound_ready && VisitLocalDpiControlPermitForTesting(
      control, htonl(0xcb007114), [&](const FWPM_FILTER0& f) {
    expect(f.layerKey == FWPM_LAYER_ALE_AUTH_CONNECT_V4 &&
               f.subLayerKey == GUID{0x541c71c5, 0x2ab4, 0x49b7,
                   {0xa1, 0xa3, 0x56, 0x4f, 0xc8, 0x5c, 0xef, 0x31}} &&
               f.flags == 0 && f.action.type == FWP_ACTION_PERMIT &&
               f.weight.type == FWP_UINT64 && f.weight.uint64 && *f.weight.uint64 == 3,
           "control socket permit must be nonpersistent and soft in the guard sublayer");
    expect(f.numFilterConditions == 6, "control permit must retain exact tuple and physical interface");
    if (f.numFilterConditions != 6) return;
    const std::array<const GUID*, 6> keys = {
        &FWPM_CONDITION_IP_PROTOCOL, &FWPM_CONDITION_IP_LOCAL_ADDRESS,
        &FWPM_CONDITION_IP_REMOTE_ADDRESS, &FWPM_CONDITION_IP_LOCAL_PORT,
        &FWPM_CONDITION_IP_REMOTE_PORT, &FWPM_CONDITION_IP_LOCAL_INTERFACE};
    for (size_t i = 0; i < keys.size(); ++i) {
      expect(f.filterCondition[i].fieldKey == *keys[i] &&
                 f.filterCondition[i].matchType == FWP_MATCH_EQUAL,
             "control permit cannot omit a tuple field or allow an address range");
    }
    const auto* c = f.filterCondition;
    expect(c[0].conditionValue.type == FWP_UINT8 && c[0].conditionValue.uint8 == IPPROTO_TCP &&
               c[1].conditionValue.type == FWP_UINT32 && c[1].conditionValue.uint32 == INADDR_LOOPBACK &&
               c[2].conditionValue.type == FWP_UINT32 && c[2].conditionValue.uint32 == 0xcb007114 &&
               c[3].conditionValue.type == FWP_UINT16 && c[3].conditionValue.uint16 == ntohs(bound.sin_port) &&
               c[4].conditionValue.type == FWP_UINT16 && c[4].conditionValue.uint16 == 443 &&
               c[5].conditionValue.type == FWP_UINT64 && c[5].conditionValue.uint64 &&
               *c[5].conditionValue.uint64 == 0x600000c000000,
           "only the held pre-connect TCP443 tuple on its physical interface may bypass our block");
  });
  expect(inspected, "exact permit must be constructible before SYN/getpeername succeeds");
  // The runtime proof follows Finish, which removes the persistent guard
  // sublayer. Exercise the same session lifecycle without touching host WFP.
  StoredPolicy permit_policy;
  auto permit_guard = create(permit_policy);
  expect(permit_guard->Start().empty(), "permit fixture could not arm guard");
  DWORD loopback_index = 0;
  const bool have_interface = ::GetBestInterface(htonl(INADDR_LOOPBACK), &loopback_index) == NO_ERROR;
  expect(have_interface, "permit fixture could not identify loopback interface");
  bool session_active = false, temporary_layer = false, filter_active = false, reject_filter = false;
  int closes = 0;
  GUID temporary_key{};
  WindowsLocalDpiControlPermitTestOps ops;
  ops.open = [&](const FWPM_SESSION0& session, void** engine) -> std::uint32_t {
    expect(session.flags == FWPM_SESSION_FLAG_DYNAMIC, "permit session must be dynamic");
    session_active = true;
    *engine = &session_active;
    return ERROR_SUCCESS;
  };
  ops.add_sublayer = [&](void*, const FWPM_SUBLAYER0& layer) -> std::uint32_t {
    expect(layer.flags == 0 && layer.providerKey == nullptr,
           "runtime sublayer must belong only to the dynamic session");
    temporary_key = layer.subLayerKey;
    temporary_layer = true;
    return ERROR_SUCCESS;
  };
  ops.add_filter = [&](void*, const FWPM_FILTER0& filter) -> std::uint32_t {
    const GUID guard_key{0x541c71c5, 0x2ab4, 0x49b7,
        {0xa1, 0xa3, 0x56, 0x4f, 0xc8, 0x5c, 0xef, 0x31}};
    expect(filter.flags == 0 && filter.action.type == FWP_ACTION_PERMIT &&
           filter.numFilterConditions == 6, "runtime permit widened the exact soft filter");
    if (reject_filter) return ERROR_ACCESS_DENIED;
    if (filter.subLayerKey == guard_key) {
      if (permit_policy.state != TransitionGuardState::kArmed)
        return static_cast<std::uint32_t>(FWP_E_SUBLAYER_NOT_FOUND);
      expect(!temporary_layer, "guarded proof created a temporary sublayer");
    } else {
      if (!temporary_layer || filter.subLayerKey != temporary_key)
        return static_cast<std::uint32_t>(FWP_E_SUBLAYER_NOT_FOUND);
      expect(!permit_guard->IsArmed(), "temporary permit bypassed an armed or unknown guard");
    }
    filter_active = true;
    return ERROR_SUCCESS;
  };
  ops.close = [&](void*) {
    session_active = false;
    temporary_layer = false;
    filter_active = false;
    ++closes;
  };
  if (bound_ready && have_interface) {
    {
      WindowsLocalDpiControlPermit permit(&ops);
      expect(permit.OpenBoundSocket(control, htonl(0xcb007114), loopback_index,
                                    !permit_guard->IsArmed()) && filter_active,
             "guarded proof must keep using the persistent guard sublayer");
    }
    expect(closes == 1 && !session_active && !filter_active && permit_guard->IsArmed(),
           "guarded proof cleanup removed the persistent guard");
    expect(permit_guard->Finish().empty() && !permit_guard->IsArmed(),
           "permit fixture did not finish the guard");
    {
      WindowsLocalDpiControlPermit permit(&ops);
      expect(permit.OpenBoundSocket(control, htonl(0xcb007114), loopback_index,
                                    !permit_guard->IsArmed()) &&
                 session_active && temporary_layer && filter_active,
             "runtime proof after guard Finish needs its own scoped dynamic sublayer");
      // Cancellation/Stop exits this scope before joining the owner.
    }
    expect(closes == 2 && !session_active && !temporary_layer && !filter_active &&
               !permit_guard->IsArmed(), "cancelled runtime proof retained WFP objects");
    reject_filter = true;
    {
      WindowsLocalDpiControlPermit permit(&ops);
      expect(!permit.OpenBoundSocket(control, htonl(0xcb007114), loopback_index,
                                     !permit_guard->IsArmed()) && temporary_layer,
             "failed filter insertion was not reported");
    }
    expect(closes == 3 && !session_active && !temporary_layer && !filter_active,
           "failed filter insertion retained the dynamic sublayer");
    reject_filter = false;
    permit_policy.state = TransitionGuardState::kIncomplete;
    permit_guard = create(permit_policy);
    {
      WindowsLocalDpiControlPermit permit(&ops);
      expect(permit_guard->IsArmed() &&
             !permit.OpenBoundSocket(control, htonl(0xcb007114), loopback_index,
                                     !permit_guard->IsArmed()) && !temporary_layer,
             "incomplete guard opened an independent permit");
    }
    expect(closes == 4 && !session_active && !temporary_layer && !filter_active,
           "incomplete guard attempt retained WFP objects");
  }
  if (control != INVALID_SOCKET) ::closesocket(control);
  if (winsock_ready) ::WSACleanup();
#endif
  return failures == 0 ? 0 : 1;
}
