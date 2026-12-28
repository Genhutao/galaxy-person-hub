import 'package:galaxy_ui/domain/models/user_profile.dart';

/// Clean domain wrappers around Galaxy Hub aggregates.

class PersonaBundle {
  final Map<String, dynamic> groups;
  final List<Map<String, dynamic>> proposals;
  final List<Map<String, dynamic>> persistentRoles;
  final int version;
  final String identity;

  const PersonaBundle({
    required this.groups,
    required this.proposals,
    required this.persistentRoles,
    required this.version,
    required this.identity,
  });

  factory PersonaBundle.fromJson(Map<String, dynamic> json) {
    final profile = asMap(json['profile']);
    final groups = asMap(profile['groups']);
    final core = asMap(groups['core']);
    return PersonaBundle(
      groups: groups,
      proposals: asMapList(json['proposals']),
      persistentRoles: asMapList(json['persistent_roles']),
      version: asInt(profile['version'], 1),
      identity: asStr(core['identity'], 'Galaxy'),
    );
  }
}

class MindSnapshot {
  final Map<String, dynamic> state;
  final List<String> labels;
  final String expression;
  final Map<String, dynamic> vision;
  final Map<String, dynamic> thresholds;
  final dynamic bandwidth;
  final String worldNow;
  final String safetyNote;
  final bool enabled;

  const MindSnapshot({
    required this.state,
    required this.labels,
    required this.expression,
    required this.vision,
    required this.thresholds,
    required this.bandwidth,
    required this.worldNow,
    required this.safetyNote,
    required this.enabled,
  });

  factory MindSnapshot.fromJson(Map<String, dynamic> json) {
    final bw = json['bandwidth'];
    return MindSnapshot(
      state: asMap(json['state']),
      labels: asStringList(json['labels']),
      expression: asStr(json['expression']),
      vision: asMap(json['vision']),
      thresholds: asMap(json['thresholds']),
      bandwidth: bw,
      worldNow: asStr(json['world_now']),
      safetyNote: asStr(json['safety_note']),
      enabled: asBool(json['enabled'], true),
    );
  }
}

class MemoryBundle {
  final Map<String, dynamic> daily;
  final Map<String, dynamic> tiers;
  final List<Map<String, dynamic>> searchItems;
  final List<Map<String, dynamic>> kbCards;
  final Map<String, dynamic> kbStatus;
  final Map<String, dynamic> core;
  final List<Map<String, dynamic>> coreRequests;

  const MemoryBundle({
    required this.daily,
    required this.tiers,
    required this.searchItems,
    required this.kbCards,
    required this.kbStatus,
    required this.core,
    required this.coreRequests,
  });
}

class WorldBundle {
  final Map<String, dynamic> environment;
  final Map<String, dynamic> world;
  final Map<String, dynamic> phone;
  final Map<String, dynamic> phoneApps;

  const WorldBundle({
    required this.environment,
    required this.world,
    required this.phone,
    required this.phoneApps,
  });
}

class ModelsBundle {
  final Map<String, dynamic> assignments;
  final List<String> agentNames;
  final List<Map<String, dynamic>> providers;
  final Map<String, dynamic> upstream;
  final List<Map<String, dynamic>> agentRuntime;

  const ModelsBundle({
    required this.assignments,
    required this.agentNames,
    required this.providers,
    required this.upstream,
    required this.agentRuntime,
  });
}
