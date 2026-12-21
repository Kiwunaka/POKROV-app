#include "service_protocol.h"
#include "service_profile_identity.h"
#include "service_events.h"

#include <algorithm>
#include <charconv>
#include <cstring>

namespace pokrov::service {

const char* EgressProbeStageName(EgressProbeStage stage) {
  switch (stage) {
    case EgressProbeStage::kTunDns: return "tun_dns";
    case EgressProbeStage::kDnsSetup: return "dns_setup";
    case EgressProbeStage::kDnsSend: return "dns_send";
    case EgressProbeStage::kDnsWait: return "dns_wait";
    case EgressProbeStage::kDnsReply: return "dns_reply";
    case EgressProbeStage::kHttpSetup: return "http_setup";
    case EgressProbeStage::kConnect: return "connect";
    case EgressProbeStage::kTls: return "tls";
    case EgressProbeStage::kSending: return "sending";
    case EgressProbeStage::kResponse: return "response";
    case EgressProbeStage::kProof: return "proof";
    case EgressProbeStage::kRetryWait: return "retry_wait";
  }
  return "invalid";
}

const char* EgressProbeOutcomeName(EgressProbeOutcome outcome) {
  switch (outcome) {
    case EgressProbeOutcome::kSucceeded: return "succeeded";
    case EgressProbeOutcome::kFailed: return "failed";
    case EgressProbeOutcome::kCancelled: return "cancelled";
    case EgressProbeOutcome::kDeadline: return "deadline";
    case EgressProbeOutcome::kTimeout: return "timeout";
  }
  return "invalid";
}

const char* EgressProbeErrorDomainName(EgressErrorDomain domain) {
  switch (domain) {
    case EgressErrorDomain::kNone: return "none";
    case EgressErrorDomain::kWin32: return "win32";
    case EgressErrorDomain::kWinsock: return "winsock";
    case EgressErrorDomain::kWinHttp: return "winhttp";
    case EgressErrorDomain::kDns: return "dns";
    case EgressErrorDomain::kNtStatus: return "ntstatus";
    case EgressErrorDomain::kHttpStatus: return "http_status";
  }
  return "invalid";
}

const char* FirstOwnedDnsStateName(FirstOwnedDnsState state) {
  switch (state) {
    case FirstOwnedDnsState::kUnknown: return "unknown";
    case FirstOwnedDnsState::kReceived: return "received";
    case FirstOwnedDnsState::kExchangeFailed: return "exchange_failed";
    case FirstOwnedDnsState::kReplyFailed: return "reply_failed";
    case FirstOwnedDnsState::kReplyWritten: return "reply_written";
  }
  return "invalid";
}

const char* EgressProbeTargetName(EgressProbeTarget target) {
  switch (target) {
    case EgressProbeTarget::kOwnedApi: return "owned_api";
    case EgressProbeTarget::kOwnedReserve: return "owned_reserve";
  }
  return "invalid";
}

std::string EncodeEgressProbeObservation(const EgressProbeObservation& observation) {
  auto result = std::string(";egress_probe_stage=") + EgressProbeStageName(observation.stage) +
      ";egress_probe_outcome=" + EgressProbeOutcomeName(observation.outcome) +
      ";egress_error_domain=" + EgressProbeErrorDomainName(observation.error_domain) +
      ";egress_error_code=" + std::to_string(observation.error_code) +
      ";egress_elapsed_ms=" + std::to_string(observation.elapsed_ms) +
      ";first_owned_dns_state=" + FirstOwnedDnsStateName(observation.first_owned_dns_state);
  if (observation.target) {
    result += std::string(";egress_probe_target=") + EgressProbeTargetName(*observation.target) +
        ";egress_owner_remaining_ms_at_entry=" + (observation.owner_remaining_ms_at_entry
            ? std::to_string(*observation.owner_remaining_ms_at_entry) : "unknown") +
        ";egress_dns_a_accepted=" + (observation.dns_a_accepted
            ? (*observation.dns_a_accepted ? "1" : "0") : "unknown");
  }
  result += std::string(";egress_http_local_is_tun=") + (observation.http_local_is_tun
      ? (*observation.http_local_is_tun ? "1" : "0") : "unknown");
  return result;
}

namespace {

void AppendUint16(std::vector<std::uint8_t>* output, std::uint16_t value) {
  output->push_back(static_cast<std::uint8_t>(value & 0xFF));
  output->push_back(static_cast<std::uint8_t>((value >> 8) & 0xFF));
}

void AppendUint32(std::vector<std::uint8_t>* output, std::uint32_t value) {
  for (int shift = 0; shift < 32; shift += 8) {
    output->push_back(static_cast<std::uint8_t>((value >> shift) & 0xFF));
  }
}

void AppendUint64(std::vector<std::uint8_t>* output, std::uint64_t value) {
  for (int shift = 0; shift < 64; shift += 8) {
    output->push_back(static_cast<std::uint8_t>((value >> shift) & 0xFF));
  }
}

std::uint16_t ReadUint16(const std::uint8_t* input) {
  return static_cast<std::uint16_t>(input[0]) |
         (static_cast<std::uint16_t>(input[1]) << 8);
}

std::uint32_t ReadUint32(const std::uint8_t* input) {
  std::uint32_t value = 0;
  for (int offset = 0; offset < 4; ++offset) {
    value |= static_cast<std::uint32_t>(input[offset]) << (offset * 8);
  }
  return value;
}

std::uint64_t ReadUint64(const std::uint8_t* input) {
  std::uint64_t value = 0;
  for (int offset = 0; offset < 8; ++offset) {
    value |= static_cast<std::uint64_t>(input[offset]) << (offset * 8);
  }
  return value;
}

bool IsBoundedAsciiControl(const std::string& value, std::size_t limit = kMaxControlBodySize) {
  return value.size() <= limit &&
         std::all_of(value.begin(), value.end(), [](unsigned char character) {
           return character >= 0x20 && character <= 0x7E;
         });
}

bool IsBoundedProfile(const std::string& value) {
  return value.size() >= 4 && value.size() <= kMaxProfileBodySize &&
         (value[0] == '0' || value[0] == '1') && value[1] == '\n' &&
         value.find('\0') == std::string::npos;
}

bool IsKnownCommand(Command command) {
  switch (command) {
    case Command::kHello:
    case Command::kStatus:
    case Command::kConnect:
    case Command::kConnectWithIdentity:
    case Command::kDisconnect:
    case Command::kCancel:
    case Command::kCancelConnectAndConfirm:
    case Command::kRecover:
    case Command::kDiagnosticState:
    case Command::kInitialize:
    case Command::kStageProfile:
    case Command::kStageBoundProfile:
    case Command::kInvalidateProfile:
    case Command::kRevokeSmartAccessLease:
    case Command::kRevokeRoutingCatalog:
    case Command::kRevokeSmartAccessPolicy:
    case Command::kRevokeRoutingCatalogService:
    case Command::kRenewSmartAccessLease:
    case Command::kConfigureSmartAccessRuntimeControl:
    case Command::kConfigureBoundSmartAccessRuntimeControl:
    case Command::kConfigureSmartAccessRenewal:
    case Command::kReadSmartAccessRestrictions:
    case Command::kAcknowledgeSmartAccessRestrictions:
    case Command::kReadSmartAccessLeases:
    case Command::kReadBootClock:
    case Command::kReadTransportNetworkContext:
    case Command::kPromoteTransportLease:
    case Command::kRevokeTransportLease:
    case Command::kReadCandidateNetwork:
    case Command::kProbeCandidate:
    case Command::kCancelCandidateProbe:
    case Command::kReplaceManagedProfile:
    case Command::kConfigureRecoveryAccess:
    case Command::kConfigureRecoveryProfiles:
    case Command::kObserveNetworkContext:
    case Command::kConnectionSpeedTest:
    case Command::kCheckServices:
    case Command::kReadTunnelTraffic:
      return true;
  }
  return false;
}

bool IsKnownStatus(Status status) {
  switch (status) {
    case Status::kNone:
    case Status::kOk:
    case Status::kInvalid:
    case Status::kUnauthorized:
    case Status::kUnsupported:
    case Status::kNotReady:
    case Status::kReplay:
    case Status::kDeadlineExceeded:
      return true;
  }
  return false;
}

bool IsValidFrame(const Frame& frame) {
  if (!IsKnownCommand(frame.command) || !IsKnownStatus(frame.status) ||
      IsZeroIdentifier(frame.correlation_id) ||
      frame.body.size() > kMaxBodySize) {
    return false;
  }

  switch (frame.kind) {
    case FrameKind::kHelloRequest:
      return frame.command == Command::kHello &&
             frame.status == Status::kNone &&
             IsZeroIdentifier(frame.session_token) &&
             IsZeroIdentifier(frame.operation_nonce) &&
             frame.deadline_unix_ms == 0 && frame.body.empty();
    case FrameKind::kRequest:
      return frame.command != Command::kHello &&
             frame.status == Status::kNone &&
             !IsZeroIdentifier(frame.session_token) &&
             !IsZeroIdentifier(frame.operation_nonce) &&
             frame.deadline_unix_ms != 0 && frame.capabilities == 0 &&
             (frame.command == Command::kConfigureBoundSmartAccessRuntimeControl
                  ? IsBoundSmartAccessRuntimeControl(frame.body)
                  : frame.command == Command::kConfigureRecoveryAccess
                  ? DecodeRecoveryAccess(frame.body).has_value()
                  : frame.command == Command::kConfigureRecoveryProfiles
                  ? DecodeRecoveryProfiles(frame.body).has_value()
                  : frame.command == Command::kObserveNetworkContext
                  ? DecodeNetworkObservation(frame.body).has_value()
                  : frame.command == Command::kProbeCandidate
                  ? DecodeCandidateProbe(frame.body).has_value()
                  : frame.command == Command::kCancelCandidateProbe
                  ? DecodeCancellationTarget(frame.body).has_value()
                  : frame.command == Command::kPromoteTransportLease
                  ? DecodeTransportLeasePromotion(frame.body).has_value()
                  : frame.command == Command::kRevokeTransportLease
                  ? DecodeTransportLeaseRevocation(frame.body).has_value()
                  : frame.command == Command::kConnectWithIdentity
                  ? DecodeBoundConnect(frame.body).has_value()
                  : (frame.command == Command::kStageProfile || frame.command == Command::kStageBoundProfile || frame.command == Command::kReplaceManagedProfile)
                  ? IsBoundedProfile(frame.body)
                   : (frame.command == Command::kConnect || frame.command == Command::kConnectionSpeedTest ||
                          frame.command == Command::kCheckServices ||
                          frame.command == Command::kRevokeRoutingCatalog ||
                         frame.command == Command::kAcknowledgeSmartAccessRestrictions || frame.command == Command::kReadSmartAccessLeases
                         ? IsProfileDigest(frame.body)
                         : (frame.command == Command::kCancel || frame.command == Command::kCancelConnectAndConfirm
                                ? DecodeCancellationTarget(frame.body).has_value()
                                : (frame.command == Command::kRevokeSmartAccessLease
                                       ? DecodeSmartAccessRevocation(frame.body).has_value()
                                       : (frame.command == Command::kRevokeSmartAccessPolicy
                                              ? IsSmartAccessPolicyRevocation(frame.body)
                                              : (frame.command == Command::kRevokeRoutingCatalogService
                                                     ? IsRoutingCatalogServiceRevocation(frame.body)
                                                     : (frame.command == Command::kRenewSmartAccessLease
                                                            ? DecodeSmartAccessRenewal(frame.body).has_value()
                                                            : (frame.command == Command::kConfigureSmartAccessRuntimeControl || frame.command == Command::kConfigureSmartAccessRenewal
                                                                   ? IsSmartAccessRuntimeControl(frame.body)
                                                                   : frame.body.empty()))))))));
    case FrameKind::kResponse:
      if (frame.status == Status::kNone ||
          IsZeroIdentifier(frame.session_token) ||
          !IsZeroIdentifier(frame.operation_nonce) ||
          frame.deadline_unix_ms != 0) {
        return false;
      }
      return (frame.command == Command::kHello || frame.capabilities == 0) &&
             IsBoundedAsciiControl(frame.body,
                 frame.command == Command::kProbeCandidate ? kMaxCandidateProbeResultBodySize :
                 frame.command == Command::kReadSmartAccessLeases ? kMaxSmartAccessLeasesBodySize :
                 frame.command == Command::kReadSmartAccessRestrictions ? kMaxRestrictionSnapshotBodySize :
                 frame.body.rfind("phase=", 0) == 0 ? kMaxRuntimeSnapshotBodySize : kMaxControlBodySize);
  }
  return false;
}

std::optional<FrameKind> DecodeKind(std::uint16_t raw_kind) {
  switch (raw_kind) {
    case static_cast<std::uint16_t>(FrameKind::kHelloRequest):
      return FrameKind::kHelloRequest;
    case static_cast<std::uint16_t>(FrameKind::kRequest):
      return FrameKind::kRequest;
    case static_cast<std::uint16_t>(FrameKind::kResponse):
      return FrameKind::kResponse;
    default:
      return std::nullopt;
  }
}

}  // namespace

bool IsRecoveryNode(const std::string& code) {
  return !code.empty() && code.size() <= 20 && code.front() != '-' && code.front() != '_' &&
      code.find_first_not_of("abcdefghijklmnopqrstuvwxyz0123456789_-") == std::string::npos;
}

std::string RecoveryCountry(const std::string& code) {
  const auto base = code.substr(0, code.find_first_of("-_"));
  if (base == "brain") return "DE";
  if (base.size() < 2 || base[0] < 'a' || base[0] > 'z' || base[1] < 'a' || base[1] > 'z' ||
      base.find_first_not_of("0123456789", 2) != std::string::npos) return {};
  if (base.compare(0, 2, "xb") == 0) return "DE";
  return {static_cast<char>(base[0] - 'a' + 'A'), static_cast<char>(base[1] - 'a' + 'A')};
}

std::optional<RecoveryAccess> DecodeRecoveryAccess(const std::string& encoded) {
  if (encoded.size() > 1536) return std::nullopt;
  std::string source;
  const auto split = std::count(encoded.begin(), encoded.end(), '\n') == 9
      ? encoded.rfind('\n') : std::string::npos;
  if (split != std::string::npos) {
    source = encoded.substr(split + 1);
    if (!IsRecoveryNode(source)) return std::nullopt;
  }
  const auto body = encoded.substr(0, split);
  std::array<std::string, 9> fields;
  std::size_t offset = 0;
  for (auto& field : fields) {
    auto end = body.find('\n', offset);
    if ((end == std::string::npos) != (&field == &fields.back())) return std::nullopt;
    field = body.substr(offset, end - offset);
    offset = end + 1;
  }
  const auto& [digest, token, until, state, country, node, client, core, features] = fields;
  if (!IsProfileDigest(digest) || token.size() != 110 || token.compare(0, 9, "pkr_vpn1.") != 0 ||
      token[45] != '.' || token.substr(9, 36).find_first_not_of("0123456789abcdef-") != std::string::npos ||
      !IsProfileDigest(token.substr(46))) return std::nullopt;
  std::uint64_t expiry = 0;
  const auto parsed = std::from_chars(until.data(), until.data() + until.size(), expiry);
  if (parsed.ec != std::errc{} || parsed.ptr != until.data() + until.size() || !expiry) return std::nullopt;
  const auto valid = [](const std::string& value, const char* extra) {
    return std::all_of(value.begin(), value.end(), [&](char c) {
      return (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') ||
             (c != 0 && std::strchr(extra, c) != nullptr);
    });
  };
  if (state.empty() || !valid(state, "_") || state == "expired_or_blocked" ||
      (!country.empty() && (country.size() != 2 || country.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZ") != std::string::npos)) ||
      node.size() > 64 || !valid(node, "-_") || client.empty() || client.size() > 64 ||
      !valid(client, ".+-") || core.size() > 64 || !valid(core, ".+-") ||
      features.empty() || features.size() > 1024 || !valid(features, "_,")) return std::nullopt;
  return RecoveryAccess{digest, token, expiry, state, country, node, client, core, features, source};
}

std::optional<RecoveryProfiles> DecodeRecoveryProfiles(const std::string& body) {
  if (body.size() > kMaxBodySize || body.size() < 64 || !IsProfileDigest(body.substr(0, 64)))
    return std::nullopt;
  RecoveryProfiles profiles{body.substr(0, 64), {}};
  // A digest alone withdraws the reserves for that tunnel.
  std::size_t offset = 64;
  while (offset < body.size()) {
    if (profiles.routes.size() == 5 || body[offset++] != '\n') return std::nullopt;
    std::string node;
    if (offset < body.size() && body[offset] == '@') {
      const auto end = body.find('\n', ++offset);
      if (end == std::string::npos || end - offset > 20) return std::nullopt;
      node = body.substr(offset, end - offset);
      if (!IsRecoveryNode(node)) return std::nullopt;
      offset = end + 1;
    }
    const auto number = [&](std::uint64_t* value) {
      const auto end = body.find('\n', offset);
      if (end == std::string::npos) return false;
      const auto parsed = std::from_chars(body.data() + offset, body.data() + end, *value);
      offset = end + 1;
      return parsed.ec == std::errc{} && parsed.ptr == body.data() + end;
    };
    std::uint64_t until = 0, size = 0;
    if (!number(&until) || !until || !number(&size) || size > body.size() - offset) return std::nullopt;
    auto profile = body.substr(offset, static_cast<std::size_t>(size));
    if (!IsBoundedProfile(profile) || (profiles.routes.empty() && ProfileDigest(profile) != profiles.digest))
      return std::nullopt;
    profiles.routes.push_back({until, std::move(profile), std::move(node)});
    offset += static_cast<std::size_t>(size);
  }
  return profiles;
}

std::string LegacyRecoveryProfiles(const std::string& body) {
  const auto profiles = DecodeRecoveryProfiles(body);
  if (!profiles) return {};
  std::string legacy = profiles->digest;
  for (const auto& route : profiles->routes) {
    legacy += "\n" + std::to_string(route.until_ms) + "\n" + std::to_string(route.body.size()) + "\n" + route.body;
  }
  return legacy;
}

bool IsConnectCommand(Command command) {
  return command == Command::kConnect || command == Command::kConnectWithIdentity || command == Command::kReplaceManagedProfile;
}

bool IsTransportNetworkContextRef(const std::string& value) {
  return value.size() == 40 && value.compare(0, 8, "network_") == 0 &&
      value.find_first_not_of("0123456789abcdef", 8) == std::string::npos;
}

bool IsCandidateProbeId(const std::string& value) {
  return !value.empty() && value.size() <= 128 &&
      value.find_first_not_of("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-") == std::string::npos;
}

std::string EncodeNetworkObservation(const NetworkObservationRequest& request) {
  const auto safe = [](const std::string& value, std::size_t limit, const char* extra) {
    return value.size() <= limit && std::all_of(value.begin(), value.end(), [extra](unsigned char c) {
      return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
          (c >= '0' && c <= '9') || (c != 0 && std::strchr(extra, c) != nullptr);
    });
  };
  const auto& id = request.report_run_id;
  if ((request.host != "api.pokrov.space" && request.host != "app.pokrov.space") ||
      request.session_token.empty() || !safe(request.session_token, 8192, ".-_") ||
      request.app_version.empty() || !safe(request.app_version, 32, ".+-") ||
      !safe(request.profile_revision, 128, " .()+'-_") ||
      !safe(request.runtime_phase, 32, "-_") || id.size() != 36 ||
      id[8] != '-' || id[13] != '-' || id[18] != '-' || id[23] != '-' ||
      id[14] != '4' || std::string("89ab").find(id[19]) == std::string::npos) return "";
  for (std::size_t i = 0; i < id.size(); ++i) {
    if (i == 8 || i == 13 || i == 18 || i == 23) continue;
    if (!((id[i] >= '0' && id[i] <= '9') || (id[i] >= 'a' && id[i] <= 'f'))) return "";
  }
  return request.host + "\n" + request.session_token + "\n" + request.app_version + "\n" +
      request.profile_revision + "\n" + request.runtime_phase + "\n" + request.report_run_id;
}

std::optional<NetworkObservationRequest> DecodeNetworkObservation(const std::string& body) {
  if (body.size() > 8704) return std::nullopt;
  std::array<std::string, 6> fields;
  std::size_t begin = 0;
  for (std::size_t i = 0; i < fields.size() - 1; ++i) {
    const auto end = body.find('\n', begin);
    if (end == std::string::npos) return std::nullopt;
    fields[i] = body.substr(begin, end - begin);
    begin = end + 1;
  }
  fields.back() = body.substr(begin);
  NetworkObservationRequest request{fields[0], fields[1], fields[2], fields[3], fields[4], fields[5]};
  if (EncodeNetworkObservation(request) != body) return std::nullopt;
  return request;
}

std::string NetworkObservationHttpRequest(const NetworkObservationRequest& request,
                                          const std::string& network_class) {
  if (EncodeNetworkObservation(request).empty() ||
      (network_class != "wifi" && network_class != "ethernet" && network_class != "other")) return "";
  const auto body = "{\"network_class\":\"" + network_class +
      "\",\"direct_observation\":true,\"source_network\":\"physical\",\"report_run_id\":\"" +
      request.report_run_id + "\",\"profile_revision\":\"" + request.profile_revision +
      "\",\"runtime_phase\":\"" + request.runtime_phase + "\"}";
  if (body.size() > 1024) return "";
  return "POST /api/client/network/context HTTP/1.1\r\nHost: " + request.host +
      "\r\nAuthorization: Bearer " + request.session_token +
      "\r\nUser-Agent: POKROV/windows/" + request.app_version +
      "\r\nContent-Type: application/json\r\nConnection: close\r\nContent-Length: " +
      std::to_string(body.size()) + "\r\n\r\n" + body;
}

std::string EncodeCandidateProbe(const CandidateProbeRequest& request) {
  if (!IsCandidateProbeId(request.probe_id) || request.timeout_ms < 1 ||
      request.timeout_ms > 60000 || !IsTransportNetworkContextRef(request.network_context_ref) ||
      request.config.empty() || request.config.find('\0') != std::string::npos ||
      request.config.size() > kMaxProfileBodySize - 256) return "";
  return request.probe_id + "\n" + std::to_string(request.timeout_ms) + "\n" +
      request.network_context_ref + "\n" + request.config;
}

std::optional<CandidateProbeRequest> DecodeCandidateProbe(const std::string& body) {
  if (body.size() > kMaxProfileBodySize) return std::nullopt;
  const auto first = body.find('\n');
  const auto second = first == std::string::npos ? first : body.find('\n', first + 1);
  const auto third = second == std::string::npos ? second : body.find('\n', second + 1);
  if (third == std::string::npos) return std::nullopt;
  CandidateProbeRequest request{body.substr(0, first), 0,
      body.substr(second + 1, third - second - 1), body.substr(third + 1)};
  const auto parsed = std::from_chars(body.data() + first + 1, body.data() + second, request.timeout_ms);
  if (parsed.ec != std::errc{} || parsed.ptr != body.data() + second ||
      EncodeCandidateProbe(request) != body) return std::nullopt;
  return request;
}

std::string EncodeBoundConnect(const BoundConnectTarget& target) {
  if (!IsProfileDigest(target.core_module_sha256) || !IsProfileDigest(target.profile_digest) ||
      target.boot_ref.size() != 40 || target.boot_ref.compare(0, 8, "windows:") != 0 ||
      target.boot_ref.find_first_not_of("0123456789abcdef", 8) != std::string::npos ||
      !IsTransportNetworkContextRef(target.network_context_ref) ||
      target.deadline_elapsed_ms > 9007199254740991ULL ||
      target.deadline_elapsed_ms <= target.started_elapsed_ms ||
      target.deadline_elapsed_ms - target.started_elapsed_ms > 86400000ULL) return "";
  return target.core_module_sha256 + "|" + target.profile_digest + "|" + target.boot_ref + "|" +
      std::to_string(target.started_elapsed_ms) + "|" + std::to_string(target.deadline_elapsed_ms) + "|" +
      target.network_context_ref;
}

std::optional<BoundConnectTarget> DecodeBoundConnect(const std::string& body) {
  if (!IsBoundedAsciiControl(body)) return std::nullopt;
  std::array<std::string, 6> fields;
  std::size_t start = 0;
  for (std::size_t i = 0; i < fields.size(); ++i) {
    const auto end = body.find('|', start);
    if ((i + 1 == fields.size()) != (end == std::string::npos)) return std::nullopt;
    fields[i] = body.substr(start, end == std::string::npos ? end : end - start);
    start = end == std::string::npos ? body.size() : end + 1;
  }
  BoundConnectTarget target{fields[0], fields[1], fields[2]};
  target.network_context_ref = fields[5];
  const auto parse = [](const std::string& text, std::uint64_t* value) {
    const auto result = std::from_chars(text.data(), text.data() + text.size(), *value);
    return result.ec == std::errc{} && result.ptr == text.data() + text.size();
  };
  if (!parse(fields[3], &target.started_elapsed_ms) || !parse(fields[4], &target.deadline_elapsed_ms) ||
      EncodeBoundConnect(target) != body) return std::nullopt;
  return target;
}

std::string EncodeCancellationTarget(const CancellationTarget& target) {
  if (IsZeroIdentifier(target.session_token) || IsZeroIdentifier(target.operation_nonce)) {
    return "";
  }
  constexpr char digits[] = "0123456789abcdef";
  std::string result;
  result.reserve(64);
  for (const auto& identifier : {target.session_token, target.operation_nonce}) {
    for (const auto byte : identifier) {
      result.push_back(digits[byte >> 4]);
      result.push_back(digits[byte & 15]);
    }
  }
  return result;
}

bool IsBoundSmartAccessRuntimeControl(const std::string& body) {
  // Fixed-size private owner prefix; the remaining bytes use the existing
  // digest/config framing. Never include this body in diagnostics.
  return body.size() > 65 && body[64] == '|' &&
      DecodeCancellationTarget(body.substr(0, 64)).has_value() &&
      IsSmartAccessRuntimeControl(body.substr(65));
}

std::optional<CancellationTarget> DecodeCancellationTarget(const std::string& body) {
  if (!IsProfileDigest(body)) return std::nullopt;  // exactly 64 lower hex bytes
  const auto digit = [](char value) {
    return value <= '9' ? value - '0' : value - 'a' + 10;
  };
  CancellationTarget result;
  for (std::size_t index = 0; index < 32; ++index) {
    const auto value = static_cast<std::uint8_t>(
        digit(body[index * 2]) * 16 + digit(body[index * 2 + 1]));
    (index < 16 ? result.session_token : result.operation_nonce)[index % 16] = value;
  }
  if (IsZeroIdentifier(result.session_token) || IsZeroIdentifier(result.operation_nonce)) {
    return std::nullopt;
  }
  return result;
}

std::optional<TransportLeasePromotion> DecodeTransportLeasePromotion(const std::string& body) {
  if (body.size() != 231 || body[64] != '|' || body[129] != '|' || body[168] != '|' ||
      body[189] != '|' || body[210] != '|' ||
      !DecodeCancellationTarget(body.substr(0, 64)) ||
      !IsProfileDigest(body.substr(65, 64)) || body.substr(130, 6) != "lease_") return std::nullopt;
  const auto hex = [](char value) {
    return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f');
  };
  if (!std::all_of(body.begin() + 136, body.begin() + 168, hex)) return std::nullopt;
  for (const auto start : {169U, 190U, 211U}) {
    for (std::size_t offset = 0; offset < 20; ++offset) {
      const char value = body[start + offset];
      if (offset == 4 || offset == 7) { if (value != '-') return std::nullopt; }
      else if (offset == 10) { if (value != 'T') return std::nullopt; }
      else if (offset == 13 || offset == 16) { if (value != ':') return std::nullopt; }
      else if (offset == 19) { if (value != 'Z') return std::nullopt; }
      else if (value < '0' || value > '9') return std::nullopt;
    }
  }
  return TransportLeasePromotion{*DecodeCancellationTarget(body.substr(0, 64)),
      body.substr(65, 64), body.substr(130, 38), body.substr(169, 20),
      body.substr(190, 20), body.substr(211, 20)};
}

std::string EncodeTransportLeasePromotion(const TransportLeasePromotion& target) {
  const auto body = EncodeCancellationTarget(target.target) + "|" + target.profile_digest + "|" +
      target.endpoint_lease_ref + "|" + target.issued_at + "|" +
      target.new_flows_until + "|" + target.active_flows_until;
  return DecodeTransportLeasePromotion(body) ? body : "";
}

std::optional<TransportLeaseRevocation> DecodeTransportLeaseRevocation(const std::string& body) {
  if (body.size() != 170 || body[64] != '|' || body[129] != '|' || body[168] != '|' ||
      (body[169] != '0' && body[169] != '1') ||
      !DecodeCancellationTarget(body.substr(0, 64)) ||
      !IsProfileDigest(body.substr(65, 64)) || body.substr(130, 6) != "lease_" ||
      !std::all_of(body.begin() + 136, body.begin() + 168, [](char value) {
        return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f');
      })) return std::nullopt;
  return TransportLeaseRevocation{*DecodeCancellationTarget(body.substr(0, 64)),
      body.substr(65, 64), body.substr(130, 38), body[169] == '1'};
}

std::string EncodeTransportLeaseRevocation(const TransportLeaseRevocation& target) {
  const auto body = EncodeCancellationTarget(target.target) + "|" + target.profile_digest + "|" +
      target.endpoint_lease_ref + "|" + (target.terminate_active ? "1" : "0");
  return DecodeTransportLeaseRevocation(body) ? body : "";
}

std::optional<SmartAccessRevocationTarget> DecodeSmartAccessRevocation(const std::string& body) {
  if (body.size() != 99 || body[64] != ':' || body[97] != ':' ||
      (body[98] != '0' && body[98] != '1') || !IsProfileDigest(body.substr(0, 64)) ||
      !std::all_of(body.begin() + 65, body.begin() + 97, [](char value) {
        return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f');
      })) return std::nullopt;
  return SmartAccessRevocationTarget{body.substr(0, 64), body.substr(65, 32), body[98] == '1'};
}

bool IsSmartAccessPolicyRevocation(const std::string& body) {
  return body.size() == 66 && body[64] == ':' &&
      (body[65] == '0' || body[65] == '1') && IsProfileDigest(body.substr(0, 64));
}

bool IsRoutingCatalogServiceRevocation(const std::string& body) {
  if (body.size() < 66 || body.size() > 129 || body[64] != ':' ||
      !IsProfileDigest(body.substr(0, 64))) return false;
  const auto alphanumeric = [](char value) {
    return (value >= 'a' && value <= 'z') || (value >= '0' && value <= '9');
  };
  return alphanumeric(body[65]) && std::all_of(body.begin() + 65, body.end(), [alphanumeric](char value) {
    return alphanumeric(value) || value == '.' || value == '_' || value == '-';
  });
}

std::string EncodeSmartAccessRevocation(const SmartAccessRevocationTarget& target) {
  const auto body = target.profile_digest + ":" + target.lease_id +
                    (target.terminate_active ? ":1" : ":0");
  return DecodeSmartAccessRevocation(body) ? body : "";
}

bool IsSmartAccessRuntimeControl(const std::string& body) {
  // Sensitive, memory-only command: 64-byte identity, separator, bounded JSON.
  // Core parses the JSON and checks its binding against this exact identity.
  return body.size() > 65 && body.size() <= 65 + 16384 && body[64] == '|' &&
         IsProfileDigest(body.substr(0, 64)) && body.find('\0') == std::string::npos;
}

std::optional<SmartAccessRenewalTarget> DecodeSmartAccessRenewal(const std::string& body) {
  if (body.size() != 193 || body[64] != '|' || body[97] != '|' || body[130] != '|' ||
      body[151] != '|' || body[172] != '|' || !IsProfileDigest(body.substr(0, 64))) return std::nullopt;
  const auto hex = [](char value) {
    return (value >= '0' && value <= '9') || (value >= 'a' && value <= 'f');
  };
  if (!std::all_of(body.begin() + 65, body.begin() + 97, hex) ||
      !std::all_of(body.begin() + 98, body.begin() + 130, hex)) return std::nullopt;
  for (const auto start : {131U, 152U, 173U}) {
    for (std::size_t offset = 0; offset < 20; ++offset) {
      const char value = body[start + offset];
      if (offset == 4 || offset == 7) { if (value != '-') return std::nullopt; }
      else if (offset == 10) { if (value != 'T') return std::nullopt; }
      else if (offset == 13 || offset == 16) { if (value != ':') return std::nullopt; }
      else if (offset == 19) { if (value != 'Z') return std::nullopt; }
      else if (value < '0' || value > '9') return std::nullopt;
    }
  }
  // Core validates calendar values, freshness, maximum lifetime and expected
  // generation atomically. No profile, endpoint or reusable credential travels here.
  return SmartAccessRenewalTarget{body.substr(0, 64), body.substr(65, 32), body.substr(98, 32),
      body.substr(131, 20), body.substr(152, 20), body.substr(173, 20)};
}

std::string EncodeSmartAccessRenewal(const SmartAccessRenewalTarget& target) {
  const auto body = target.profile_digest + "|" + target.expected_lease_id + "|" + target.next_lease_id + "|" +
      target.issued_at + "|" + target.new_flows_until + "|" + target.active_flows_until;
  return DecodeSmartAccessRenewal(body) ? body : "";
}

bool IsZeroIdentifier(const Identifier& value) {
  return std::all_of(value.begin(), value.end(),
                     [](std::uint8_t byte) { return byte == 0; });
}

std::optional<std::size_t> ExpectedFrameSize(const void* header,
                                             std::size_t header_size) {
  if (header == nullptr || header_size != kFrameHeaderSize) {
    return std::nullopt;
  }
  const auto* bytes = static_cast<const std::uint8_t*>(header);
  const auto body_size = ReadUint32(bytes + 12);
  if (ReadUint32(bytes) != kFrameMagic ||
      ReadUint16(bytes + 4) != kProtocolVersion ||
      body_size > kMaxBodySize) {
    return std::nullopt;
  }
  return kFrameHeaderSize + body_size;
}

std::vector<std::uint8_t> Encode(const Frame& frame) {
  if (!IsValidFrame(frame)) {
    return {};
  }

  std::vector<std::uint8_t> output;
  output.reserve(kFrameHeaderSize + frame.body.size());
  AppendUint32(&output, kFrameMagic);
  AppendUint16(&output, kProtocolVersion);
  AppendUint16(&output, static_cast<std::uint16_t>(frame.kind));
  AppendUint16(&output, static_cast<std::uint16_t>(frame.command));
  AppendUint16(&output, static_cast<std::uint16_t>(frame.status));
  AppendUint32(&output, static_cast<std::uint32_t>(frame.body.size()));
  output.insert(output.end(), frame.correlation_id.begin(),
                frame.correlation_id.end());
  output.insert(output.end(), frame.session_token.begin(),
                frame.session_token.end());
  output.insert(output.end(), frame.operation_nonce.begin(),
                frame.operation_nonce.end());
  AppendUint64(&output, frame.deadline_unix_ms);
  AppendUint64(&output, frame.capabilities);
  output.insert(output.end(), frame.body.begin(), frame.body.end());
  return output;
}

std::optional<Frame> Decode(const void* frame, std::size_t frame_size) {
  if (frame == nullptr || frame_size < kFrameHeaderSize ||
      frame_size > kMaxFrameSize) {
    return std::nullopt;
  }
  const auto* bytes = static_cast<const std::uint8_t*>(frame);
  const auto expected_size = ExpectedFrameSize(bytes, kFrameHeaderSize);
  const auto kind = DecodeKind(ReadUint16(bytes + 6));
  if (!expected_size.has_value() || *expected_size != frame_size ||
      !kind.has_value()) {
    return std::nullopt;
  }

  Frame decoded{
      *kind,
      static_cast<Command>(ReadUint16(bytes + 8)),
      static_cast<Status>(ReadUint16(bytes + 10)),
  };
  std::memcpy(decoded.correlation_id.data(), bytes + 16,
              decoded.correlation_id.size());
  std::memcpy(decoded.session_token.data(), bytes + 32,
              decoded.session_token.size());
  std::memcpy(decoded.operation_nonce.data(), bytes + 48,
              decoded.operation_nonce.size());
  decoded.deadline_unix_ms = ReadUint64(bytes + 64);
  decoded.capabilities = ReadUint64(bytes + 72);
  decoded.body.assign(reinterpret_cast<const char*>(bytes + kFrameHeaderSize),
                      frame_size - kFrameHeaderSize);
  if (!IsValidFrame(decoded)) {
    return std::nullopt;
  }
  return decoded;
}

}  // namespace pokrov::service
