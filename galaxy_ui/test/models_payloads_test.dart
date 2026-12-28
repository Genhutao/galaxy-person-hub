import 'package:flutter_test/flutter_test.dart';
import 'package:galaxy_ui/ui/features/models/models_payloads.dart';

import 'models_test_support.dart';

void main() {
  group('reasoning effort helpers', () {
    test('normalizeReasoningEffort folds default/auto/whitespace to empty', () {
      expect(normalizeReasoningEffort(''), '');
      expect(normalizeReasoningEffort('  '), '');
      expect(normalizeReasoningEffort('default'), '');
      expect(normalizeReasoningEffort('AUTO'), '');
      expect(normalizeReasoningEffort(' HIGH '), 'high');
      expect(normalizeReasoningEffort('low'), 'low');
    });

    test('labels cover the page options and bulk dialog options', () {
      expect(kReasoningEffortValues, ['', 'low', 'medium', 'high']);
      expect(kReasoningEffortLabels[''], '默认');
      expect(kBulkReasoningEffortLabels[''], '默认（空）');
      expect(reasoningEffortLabel('high'), 'high');
      expect(reasoningEffortLabel('high', bulk: true), 'high');
      expect(reasoningEffortLabel('', bulk: true), '默认（空）');
      expect(reasoningEffortLabel('default'), '默认');
      expect(reasoningEffortLabel('medium', bulk: true), 'medium');
    });
  });

  group('model list parsing and discovery merge', () {
    test('parseModelIdList trims, dedupes and splits on comma / Chinese comma / newline', () {
      expect(
        parseModelIdList(' alpha , beta，alpha\ngamma,  , delta '),
        ['alpha', 'beta', 'gamma', 'delta'],
      );
      expect(parseModelIdList(''), isEmpty);
      expect(parseModelIdList('  ,，\n '), isEmpty);
    });

    test('mergeDiscoveredModelIds keeps existing order first, appends new ids, dedupes', () {
      final merged = mergeDiscoveredModelIds(
        existing: ['deepseek-v4-pro', 'deepseek-v4-flash'],
        discovered: ['deepseek-v4-flash', 'qwen3-max', 'deepseek-v4-pro', 'glm-5', 'qwen3-max'],
      );
      expect(merged, [
        'deepseek-v4-pro',
        'deepseek-v4-flash',
        'qwen3-max',
        'glm-5',
      ]);
      // Deterministic: same inputs -> same output regardless of repeats.
      expect(
        mergeDiscoveredModelIds(
          existing: ['deepseek-v4-pro', 'deepseek-v4-flash'],
          discovered: ['deepseek-v4-flash', 'qwen3-max', 'deepseek-v4-pro', 'glm-5', 'qwen3-max'],
        ),
        merged,
      );
      expect(
        mergeDiscoveredModelIds(existing: const [], discovered: const ['b', 'a', 'b']),
        ['b', 'a'],
      );
      expect(
        mergeDiscoveredModelIds(existing: const ['a'], discovered: const []),
        ['a'],
      );
    });
  });

  group('provider save payloads', () {
    final existingModels = <String, Map<String, dynamic>>{
      'deepseek-v4-flash': <String, dynamic>{
        'id': 'deepseek-v4-flash',
        'reasoning_efforts': <String>['low', 'medium', 'high'],
        'default_effort': 'high',
      },
      'deepseek-v4-pro': <String, dynamic>{'id': 'deepseek-v4-pro'},
    };

    test('blank key keeps stored key: no api_key / clear_api_key, hidden env preserved', () {
      final body = buildProviderPayload(
        id: ' opendesign ',
        displayName: '  ',
        baseUrl: ' https://api.opendesign.example/v1 ',
        models: ['deepseek-v4-pro', 'deepseek-v4-flash', 'deepseek-v4-pro', 'new-model'],
        apiKeyEnv: 'GALAXY_PROVIDER_OPENDESIGN_KEY',
        existingModels: existingModels,
      );
      expect(body['id'], 'opendesign');
      expect(body['display_name'], 'opendesign'); // falls back to id
      expect(body['base_url'], 'https://api.opendesign.example/v1');
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(body.containsKey('api_key'), isFalse);
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['models'], [
        {'id': 'deepseek-v4-pro'},
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'new-model'},
      ]);
      // The stored key is never readable from the payload builder output.
      expect(body.toString(), isNot(contains('sk-')));
    });

    test('typed key is trimmed and included as api_key without clearing', () {
      final body = buildProviderPayload(
        id: 'opendesign',
        displayName: 'OpenDesign',
        baseUrl: 'https://api.opendesign.example/v1',
        models: ['deepseek-v4-flash'],
        apiKeyEnv: 'GALAXY_PROVIDER_OPENDESIGN_KEY',
        apiKey: '  sk-live-typed-key  ',
        existingModels: existingModels,
      );
      expect(body['api_key'], 'sk-live-typed-key');
      expect(body.containsKey('clear_api_key'), isFalse);
      expect(body['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(body['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
      ]);
    });

    test('clear flag is emitted explicitly and wins over a typed key', () {
      final clearBody = buildProviderPayload(
        id: 'opendesign',
        displayName: 'OpenDesign',
        baseUrl: 'https://api.opendesign.example/v1',
        models: ['deepseek-v4-flash'],
        apiKeyEnv: 'GALAXY_PROVIDER_OPENDESIGN_KEY',
        clearApiKey: true,
      );
      expect(clearBody['clear_api_key'], isTrue);
      expect(clearBody.containsKey('api_key'), isFalse);
      expect(clearBody['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');

      final both = buildProviderPayload(
        id: 'opendesign',
        displayName: 'OpenDesign',
        baseUrl: 'https://api.opendesign.example/v1',
        models: ['deepseek-v4-flash'],
        apiKey: 'sk-ignored',
        clearApiKey: true,
      );
      expect(both['clear_api_key'], isTrue);
      expect(both.containsKey('api_key'), isFalse);
    });

    test('new provider sends empty hidden env and typed key', () {
      final body = buildProviderPayload(
        id: 'newprov',
        displayName: 'New Provider',
        baseUrl: 'https://api.new.example/v1',
        models: ['m1'],
        apiKey: 'sk-new',
      );
      expect(body['api_key'], 'sk-new');
      expect(body['api_key_env'], '');
      expect(body['models'], [
        {'id': 'm1'},
      ]);
    });

    test('buildProviderClearBody wraps providers map, clears key only, preserves fields', () {
      final existing = sampleProvider(
        id: 'opendesign',
        configured: true,
        masked: '••••••••abcd',
        source: 'stored',
      );
      final body = buildProviderClearBody(existing);
      expect(body.keys, ['providers']);
      final providers = body['providers'] as Map<String, dynamic>;
      expect(providers.keys, ['opendesign']);
      final entry = providers['opendesign'] as Map<String, dynamic>;
      expect(entry['id'], 'opendesign');
      expect(entry['display_name'], 'OpenDesign 直连');
      expect(entry['base_url'], 'https://api.opendesign.example/v1');
      expect(entry['api_key_env'], 'GALAXY_PROVIDER_OPENDESIGN_KEY');
      expect(entry['clear_api_key'], isTrue);
      expect(entry.containsKey('api_key'), isFalse);
      expect(entry['models'], [
        {
          'id': 'deepseek-v4-flash',
          'reasoning_efforts': ['low', 'medium', 'high'],
          'default_effort': 'high',
        },
        {'id': 'deepseek-v4-pro'},
      ]);
    });

    test('findProviderInResponse locates the updated provider in list or single shape', () {
      final res = <String, dynamic>{
        'ok': true,
        'providers': <dynamic>[
          sampleProvider(id: 'other', masked: '••••1111'),
          sampleProvider(id: 'opendesign', masked: '••••wxyz'),
        ],
      };
      expect(findProviderInResponse(res, 'opendesign')?['api_key_masked'], '••••wxyz');
      expect(findProviderInResponse(res, 'missing'), isNull);
      final single = <String, dynamic>{
        'ok': true,
        'provider': sampleProvider(id: 'solo', masked: '••••solo'),
      };
      expect(findProviderInResponse(single, 'solo')?['api_key_masked'], '••••solo');
      expect(findProviderInResponse(<String, dynamic>{'ok': true}, 'solo'), isNull);
    });

    test('providerModelsById indexes duplicate ids only once', () {
      final indexed = providerModelsById(<String, dynamic>{
        'models': <dynamic>[
          {'id': 'a', 'default_effort': 'low'},
          {'id': 'a', 'default_effort': 'high'},
          {'model': 'b'},
          {'id': ''},
        ],
      });
      expect(indexed.keys, ['a', 'b']);
      expect(indexed['a']!['default_effort'], 'low');
      expect(providerModelsById(null), isEmpty);
    });
  });

  group('provider key status labels', () {
    test('configured with mask mirrors the server masked tail', () {
      final s = resolveProviderKeyStatus(
        sampleProvider(configured: true, masked: '••••••••abcd', source: 'stored'),
      );
      expect(s.configured, isTrue);
      expect(s.chipLabel, '已配置 · ••••••••abcd');
      expect(s.helperText, '已配置（••••••••abcd）· 留空保持不变，输入新值即覆盖');
      expect(s.canClearStored, isTrue);
      expect(s.effectiveConfigured, isTrue);
    });

    test('configured without mask avoids empty parentheses and offers clear', () {
      final s = resolveProviderKeyStatus(
        sampleProvider(configured: true, masked: '', source: 'env'),
      );
      expect(s.chipLabel, '已配置');
      expect(s.helperText, '已配置 · 留空保持不变，输入新值即覆盖');
      expect(s.canClearStored, isTrue);
    });

    test('unconfigured provider shows amber state and fill-in helper', () {
      final s = resolveProviderKeyStatus(
        sampleProvider(configured: false, masked: '', source: 'none'),
      );
      expect(s.configured, isFalse);
      expect(s.chipLabel, '未配置');
      expect(s.helperText, '填写 API Key（直接保存到服务端，不在界面回显）');
      expect(s.canClearStored, isFalse);
      expect(s.effectiveConfigured, isFalse);
    });

    test('loopback provider without key shows 本机免密钥 and no clear action', () {
      final s = resolveProviderKeyStatus(
        sampleProvider(
          configured: false,
          localNoKey: true,
          masked: '',
          source: 'loopback',
          baseUrl: 'http://127.0.0.1:18080/v1',
        ),
      );
      expect(s.chipLabel, '本机免密钥');
      expect(s.helperText, '填写 API Key（直接保存到服务端，不在界面回显）');
      expect(s.canClearStored, isFalse);
      expect(s.effectiveConfigured, isTrue);
    });

    test('loopback provider with a stored key can still clear it', () {
      final stored = resolveProviderKeyStatus(
        sampleProvider(
          configured: true,
          localNoKey: true,
          masked: '••••local',
          source: 'stored',
          baseUrl: 'http://127.0.0.1:18080/v1',
        ),
      );
      expect(stored.chipLabel, '已配置 · ••••local');
      expect(stored.canClearStored, isTrue);

      final loopbackOnly = resolveProviderKeyStatus(
        sampleProvider(
          configured: true,
          localNoKey: true,
          masked: '',
          source: 'loopback',
          baseUrl: 'http://127.0.0.1:18080/v1',
        ),
      );
      expect(loopbackOnly.chipLabel, '本机免密钥');
      expect(loopbackOnly.canClearStored, isFalse);
    });

    test('null provider (add mode) resolves to 未配置', () {
      final s = resolveProviderKeyStatus(null);
      expect(s.chipLabel, '未配置');
      expect(s.helperText, '填写 API Key（直接保存到服务端，不在界面回显）');
      expect(s.canClearStored, isFalse);
    });

    test('providerCardKeyLabel renders status from server fields only', () {
      expect(
        providerCardKeyLabel(sampleProvider(configured: true, masked: '••••abcd')),
        '密钥已配置 · ••••abcd',
      );
      expect(
        providerCardKeyLabel(sampleProvider(configured: true, masked: '')),
        '密钥已配置',
      );
      expect(
        providerCardKeyLabel(
          sampleProvider(configured: false, masked: '', source: 'none'),
        ),
        '未配置',
      );
      expect(
        providerCardKeyLabel(
          sampleProvider(
            configured: false,
            localNoKey: true,
            masked: '',
            source: 'loopback',
          ),
        ),
        '本机免密钥',
      );
      expect(
        providerCardKeyLabel(
          sampleProvider(
            configured: true,
            localNoKey: true,
            masked: '',
            source: 'loopback',
          ),
        ),
        '本机免密钥',
      );
      expect(
        providerCardKeyLabel(
          sampleProvider(
            configured: true,
            localNoKey: true,
            masked: '••••loop',
            source: 'stored',
          ),
        ),
        '密钥已配置 · ••••loop',
      );
    });
  });

  group('one-click bulk assignment patch', () {
    final routeKey = 'opendesign::deepseek-v4-flash';

    test('all scope writes explicit main + explicit entry for all 11 agents', () {
      final patch = buildBulkAssignmentsPatch(
        provider: 'opendesign',
        model: 'deepseek-v4-flash',
        reasoningEffort: 'high',
        unassignedOnly: false,
        agentNames: kTestAgentNames,
      );
      expect(patch.keys.toSet(), {'main', 'agents'});
      expect(patch['main'], {
        'provider': 'opendesign',
        'model': 'deepseek-v4-flash',
        'mode': 'model',
        'reasoning_effort': 'high',
      });
      final agents = patch['agents'] as Map<String, dynamic>;
      expect(agents.keys.toList(), kTestAgentNames);
      expect(agents.length, 11);
      expect(agents.containsKey('*'), isFalse);
      for (final name in kTestAgentNames) {
        expect(agents[name], {
          'provider': 'opendesign',
          'model': 'deepseek-v4-flash',
          'reasoning_effort': 'high',
        });
      }
      expect(routeKey, 'opendesign::deepseek-v4-flash');
    });

    test('all scope always includes reasoning_effort (empty means default) and dedupes names', () {
      final patch = buildBulkAssignmentsPatch(
        provider: 'opendesign',
        model: 'deepseek-v4-flash',
        reasoningEffort: 'default',
        unassignedOnly: false,
        agentNames: ['manager', 'planner', 'manager', '  ', 'planner'],
      );
      expect(patch['main'], {
        'provider': 'opendesign',
        'model': 'deepseek-v4-flash',
        'mode': 'model',
        'reasoning_effort': '',
      });
      expect((patch['agents'] as Map<String, dynamic>).keys.toList(), ['manager', 'planner']);
      for (final v in (patch['agents'] as Map<String, dynamic>).values) {
        expect((v as Map<String, dynamic>).containsKey('reasoning_effort'), isTrue);
        expect(v['reasoning_effort'], '');
      }
    });

    test('unassigned scope only writes agents whose current model is empty; main untouched', () {
      final current = <String, String>{
        'manager': 'opendesign::deepseek-v4-pro',
        'context_curator': '',
        'kb_ingestion': '  ',
        'l4_curator': 'deepseek-v4-flash',
        'mind_curator': '',
        'world_narrator': '',
        'reviewer_evidence': '',
        'reviewer_logic': 'other::model',
        'reviewer_safety': '',
        'executor_archivist': '',
        'planner': '',
      };
      final patch = buildBulkAssignmentsPatch(
        provider: 'opendesign',
        model: 'deepseek-v4-flash',
        reasoningEffort: 'medium',
        unassignedOnly: true,
        agentNames: kTestAgentNames,
        currentAgentModels: current,
      );
      expect(patch.containsKey('main'), isFalse);
      expect(patch.keys.toSet(), {'agents'});
      final agents = patch['agents'] as Map<String, dynamic>;
      expect(agents.keys.toList(), [
        'context_curator',
        'kb_ingestion',
        'mind_curator',
        'world_narrator',
        'reviewer_evidence',
        'reviewer_safety',
        'executor_archivist',
        'planner',
      ]);
      expect(agents.containsKey('manager'), isFalse);
      expect(agents.containsKey('l4_curator'), isFalse);
      expect(agents.containsKey('reviewer_logic'), isFalse);
      expect(agents.keys.length, 8);
      for (final v in agents.values) {
        expect(v, {
          'provider': 'opendesign',
          'model': 'deepseek-v4-flash',
          'reasoning_effort': 'medium',
        });
      }
    });

    test('unassigned scope treats missing current model entries as unassigned', () {
      final patch = buildBulkAssignmentsPatch(
        provider: 'opendesign',
        model: 'deepseek-v4-flash',
        reasoningEffort: 'low',
        unassignedOnly: true,
        agentNames: ['manager', 'planner'],
        currentAgentModels: {'manager': 'opendesign::deepseek-v4-pro'},
      );
      expect(patch, {
        'agents': {
          'planner': {
            'provider': 'opendesign',
            'model': 'deepseek-v4-flash',
            'reasoning_effort': 'low',
          },
        },
      });
    });

    test('unassigned scope with no unassigned agents yields an empty patch', () {
      final current = <String, String>{
        for (final n in kTestAgentNames) n: 'opendesign::deepseek-v4-flash',
      };
      final patch = buildBulkAssignmentsPatch(
        provider: 'opendesign',
        model: 'deepseek-v4-pro',
        reasoningEffort: 'high',
        unassignedOnly: true,
        agentNames: kTestAgentNames,
        currentAgentModels: current,
      );
      expect(patch, isEmpty);
    });

    test('empty model yields an empty patch in both scopes', () {
      expect(
        buildBulkAssignmentsPatch(
          provider: 'opendesign',
          model: '  ',
          reasoningEffort: 'high',
          unassignedOnly: false,
          agentNames: kTestAgentNames,
        ),
        isEmpty,
      );
      expect(
        buildBulkAssignmentsPatch(
          provider: 'opendesign',
          model: '',
          reasoningEffort: 'high',
          unassignedOnly: true,
          agentNames: kTestAgentNames,
          currentAgentModels: const {},
        ),
        isEmpty,
      );
    });

    test('bare model route keeps empty provider but still writes mode=model', () {
      final patch = buildBulkAssignmentsPatch(
        provider: '',
        model: 'deepseek-v4-flash',
        reasoningEffort: 'high',
        unassignedOnly: false,
        agentNames: ['manager', 'planner'],
      );
      expect(patch['main'], {
        'provider': '',
        'model': 'deepseek-v4-flash',
        'mode': 'model',
        'reasoning_effort': 'high',
      });
      expect((patch['agents'] as Map<String, dynamic>)['manager'], {
        'provider': '',
        'model': 'deepseek-v4-flash',
        'reasoning_effort': 'high',
      });
    });

    test('unassignedAgentNames preserves order and dedupes', () {
      expect(
        unassignedAgentNames(
          agentNames: ['b', 'a', 'b', 'c', 'a'],
          currentAgentModels: {'b': 'p::m', 'a': ''},
        ),
        ['a', 'c'],
      );
      expect(uniqueAgentNames(['x', ' x ', '', 'y', 'x']), ['x', 'y']);
    });
  });
}
