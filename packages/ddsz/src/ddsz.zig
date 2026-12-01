//! ddsz — a DDS/RTPS implementation in Zig.
//!
//! Protocol scope: RTPS 2.5 wire format, SPDP/SEDP discovery, reliable and
//! best-effort user data over UDP. Shared-memory transport is intentionally out
//! of scope; the goal is the strongest protocol implementation available.

const std = @import("std");

pub const cdr = @import("cdr.zig");
/// IDL-to-Zig compiler used by the `ddsz-idlc` tool.
pub const idl = @import("idl.zig");
pub const rtps = struct {
    pub const types = @import("rtps/types.zig");
    pub const wire = @import("rtps/wire.zig");
    pub const parameter = @import("rtps/parameter.zig");
};

pub const transport = @import("transport/socket.zig");
pub const tcp = @import("transport/tcp.zig");
pub const rtcp = @import("transport/rtcp.zig");
pub const tls = @import("transport/tls.zig");
pub const discovery = struct {
    pub const spdp = @import("discovery/spdp.zig");
    pub const sedp = @import("discovery/sedp.zig");
    pub const participant_message = @import("discovery/participant_message.zig");
};
pub const dds = struct {
    pub const qos = @import("dds/qos.zig");
    pub const qos_profiles = @import("dds/qos_profiles.zig");
    pub const coherent = @import("dds/coherent.zig");
    pub const content_filter = @import("dds/content_filter.zig");
    pub const content_filtered_topic = @import("dds/content_filtered_topic.zig");
    pub const multi_topic = @import("dds/multi_topic.zig");
    pub const ordered = @import("dds/ordered.zig");
    pub const status = @import("dds/status.zig");
    pub const filter = @import("dds/filter.zig");
    pub const property = @import("dds/property.zig");
    pub const data_tags = @import("dds/data_tags.zig");
    pub const topic = @import("dds/topic.zig");
    pub const rpc = @import("dds/rpc.zig");
    pub const key = @import("dds/key.zig");
    pub const xtypes = @import("dds/xtypes.zig");
    pub const security = @import("dds/security.zig");
    pub const security_exchange = @import("dds/security_exchange.zig");
    pub const security_handshake = @import("dds/security_handshake.zig");
    pub const security_kex = @import("dds/security_kex.zig");
    pub const security_cert = @import("dds/security_cert.zig");
    pub const security_keyexchange = @import("dds/security_keyexchange.zig");
    pub const security_endpoint = @import("dds/security_endpoint.zig");
    pub const security_governance = @import("dds/security_governance.zig");
    pub const security_permissions = @import("dds/security_permissions.zig");
    pub const security_auth = @import("dds/security_auth.zig");
    pub const security_log = @import("dds/security_log.zig");
    pub const security_participant = @import("dds/security_participant.zig");
    pub const persistence = @import("dds/persistence.zig");
    pub const builtin = @import("dds/builtin.zig");
    pub const typed = @import("dds/typed.zig");
    pub const dynamic_data = @import("dds/dynamic_data.zig");
    pub const reader = @import("dds/reader.zig");
    pub const participant = @import("dds/participant.zig");
    pub const waitset = @import("dds/waitset.zig");
    pub const Participant = participant.Participant;
    pub const ParticipantConfig = participant.Config;
    pub const ParticipantQos = participant.ParticipantQos;
    pub const BuiltinSubscriber = participant.BuiltinSubscriber;
    pub const ParticipantListener = participant.ParticipantListener;
    pub const ParticipantDiscoveryInfo = participant.ParticipantDiscoveryInfo;
    pub const Topic = participant.Topic;
    pub const TopicQos = participant.TopicQos;
    pub const ContentFilteredTopic = participant.ContentFilteredTopic;
    pub const MultiTopic = participant.MultiTopic;
    pub const MultiTopicReader = multi_topic.Reader;
    pub const MultiTopicSource = multi_topic.Source;
    pub const TopicDescription = participant.TopicDescription;
    pub const Publisher = participant.Publisher;
    pub const PublisherQos = participant.PublisherQos;
    pub const PublisherListener = participant.PublisherListener;
    pub const Subscriber = participant.Subscriber;
    pub const SubscriberQos = participant.SubscriberQos;
    pub const SubscriberListener = participant.SubscriberListener;
    pub const DiscoveredParticipant = participant.DiscoveredParticipant;
    pub const DynamicType = dynamic_data.DynamicType;
    pub const DynamicTypeBuilder = dynamic_data.TypeBuilder;
    pub const DynamicValue = dynamic_data.Value;
    pub const DynamicData = dynamic_data.Data;
    pub const DynamicMapEntry = dynamic_data.MapEntry;
    pub const DynamicUnionValue = dynamic_data.UnionValue;
    pub const DynamicWriter = dynamic_data.Writer;
    pub const DynamicReader = dynamic_data.Reader;
};

pub const Participant = dds.Participant;
pub const ParticipantConfig = dds.ParticipantConfig;
pub const applyParticipantProfile = dds.participant.applyParticipantProfile;
pub const AppliedParticipantProfile = dds.participant.AppliedParticipantProfile;
pub const ParticipantQos = dds.ParticipantQos;
pub const BuiltinSubscriber = dds.BuiltinSubscriber;
pub const ParticipantListener = dds.ParticipantListener;
pub const ParticipantDiscoveryInfo = dds.ParticipantDiscoveryInfo;
pub const Topic = dds.Topic;
pub const TopicQos = dds.TopicQos;
pub const ContentFilteredTopic = dds.ContentFilteredTopic;
pub const MultiTopic = dds.MultiTopic;
pub const MultiTopicReader = dds.MultiTopicReader;
pub const MultiTopicSource = dds.MultiTopicSource;
pub const TopicDescription = dds.TopicDescription;
pub const Publisher = dds.Publisher;
pub const PublisherQos = dds.PublisherQos;
pub const PublisherListener = dds.PublisherListener;
pub const Subscriber = dds.Subscriber;
pub const SubscriberQos = dds.SubscriberQos;
pub const SubscriberListener = dds.SubscriberListener;
pub const TcpTlsConfig = dds.participant.TcpTlsConfig;
pub const TypedWriter = dds.typed.Writer;
pub const TypedReader = dds.typed.Reader;
pub const KeyedWriter = dds.typed.KeyedWriter;
pub const DynamicType = dds.dynamic_data.DynamicType;
pub const DynamicTypeBuilder = dds.dynamic_data.TypeBuilder;
pub const DynamicValue = dds.dynamic_data.Value;
pub const DynamicData = dds.dynamic_data.Data;
pub const DynamicMapEntry = dds.dynamic_data.MapEntry;
pub const DynamicUnionValue = dds.dynamic_data.UnionValue;
pub const DynamicWriter = dds.dynamic_data.Writer;
pub const DynamicReader = dds.dynamic_data.Reader;
/// Wrap a type as a named IDL typedef for XTypes type discovery.
pub const Alias = dds.xtypes.Alias;
/// Wrap a struct as an IDL `@appendable` type (XCDR2 delimiter header).
pub const Appendable = dds.xtypes.Appendable;
pub const AppendableNamed = dds.xtypes.AppendableNamed;
/// Wrap a struct as an IDL `@mutable` type (XCDR2 PL_CDR2).
pub const Mutable = dds.xtypes.Mutable;
pub const MutableNamed = dds.xtypes.MutableNamed;
/// Wrap an enum as an IDL `@appendable` enum.
pub const AppendableEnum = dds.xtypes.AppendableEnum;
/// IDL map mapping (`Map(K, V, bound)`).
pub const Map = dds.xtypes.Map;
/// IDL bounded sequence mapping (`Sequence(T, bound)`).
pub const Sequence = dds.xtypes.Sequence;
/// IDL union descriptor for integer discriminators, multiple labels and
/// `default:` members.
pub const UnionInfo = dds.xtypes.UnionInfo;
pub const UnionCaseInfo = dds.xtypes.UnionCaseInfo;
pub const WaitSet = dds.waitset.WaitSet;
pub const ReadCondition = dds.waitset.ReadCondition;
pub const QueryCondition = dds.waitset.QueryCondition;
pub const TypedQueryCondition = dds.typed.QueryCondition;
pub const StatusCondition = dds.waitset.StatusCondition;
pub const GuardCondition = dds.waitset.GuardCondition;
pub const SampleStateMask = dds.waitset.SampleStateMask;
pub const ViewStateMask = dds.waitset.ViewStateMask;
pub const InstanceStateMask = dds.waitset.InstanceStateMask;
pub const StatusKind = dds.status.StatusKind;
pub const ReaderStatus = dds.status.ReaderStatus;
pub const WriterStatus = dds.status.WriterStatus;
pub const RemoteEndpointInfo = dds.participant.RemoteEndpointInfo;
pub const DiscoveredTopic = dds.participant.Participant.DiscoveredTopic;
pub const SampleInfo = dds.participant.SampleInfo;
pub const WriteParams = dds.participant.WriteParams;
pub const rpc = dds.rpc;
pub const Loan = dds.reader.Loan;
pub const LoanedSample = dds.reader.LoanedSample;
pub const SampleIdentity = rtps.types.SampleIdentity;
pub const SampleState = dds.participant.SampleState;
pub const ViewState = dds.participant.ViewState;
pub const InstanceState = dds.participant.InstanceState;
pub const BuiltinReader = dds.builtin.Reader;
pub const BuiltinTopic = dds.builtin.Kind;

pub const Time = rtps.types.Timestamp;
pub const Duration = rtps.types.Duration;
pub const Guid = rtps.types.Guid;
pub const GuidPrefix = rtps.types.GuidPrefix;
pub const EntityId = rtps.types.EntityId;
pub const Locator = rtps.types.Locator;
pub const SequenceNumber = rtps.types.SequenceNumber;

test {
    std.testing.refAllDecls(@This());
    _ = cdr;
    _ = idl;
    _ = rtps.types;
    _ = rtps.wire;
    _ = rtps.parameter;
    _ = transport;
    _ = tcp;
    _ = tls;
    _ = rtcp;
    _ = discovery.spdp;
    _ = discovery.sedp;
    _ = discovery.participant_message;
    _ = dds;
    _ = @import("dds/reactor_loop.zig");
    _ = dds.waitset;
    _ = dds.filter;
    _ = dds.key;
    _ = dds.xtypes;
    _ = dds.security;
    _ = dds.security_exchange;
    _ = dds.security_handshake;
    _ = dds.security_kex;
    _ = dds.security_cert;
    _ = dds.security_keyexchange;
    _ = dds.security_endpoint;
    _ = dds.security_governance;
    _ = dds.security_permissions;
    _ = dds.data_tags;
    _ = dds.qos_profiles;
    _ = dds.security_auth;
    _ = dds.security_participant;
    _ = dds.builtin;
    _ = dds.status;
}
