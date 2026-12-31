import 'dart:convert';

import 'package:echoread/business/utils/sp_utils.dart';
import 'package:echoread/business/webdav/webdav_api.dart';
import 'package:echoread/business/webdav/webdav_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// 分类/标签的存取：预设清单、自定义增删、书分类 set/get/清除、标签存取、
/// 路径 hash 关联（不同路径互不串、坏数据不炸）。
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    SPUtils.prefs = await SharedPreferences.getInstance();
  });

  group('预设分类', () {
    test('9 个预设 key，无重复', () {
      expect(WebDavStore.presetCategoryKeys, hasLength(9));
      expect(WebDavStore.presetCategoryKeys.toSet(), hasLength(9));
      expect(WebDavStore.presetCategoryKeys, containsAll(<String>[
        'fantasy_cultivation',
        'urban_romance',
        'wuxia_xianxia',
        'mystery_detective',
        'history_military',
        'scifi_future',
        'horror_supernatural',
        'classic_literature',
        'others',
      ]));
    });
  });

  group('自定义分类', () {
    test('输入即创建：trim 后非空、不与预设/既有重名', () {
      expect(WebDavStore.addCustomCategory('  我的分类 '), isTrue, reason: '前后空白被去掉');
      expect(WebDavStore.loadCustomCategories(), ['我的分类']);
      expect(WebDavStore.addCustomCategory('我的分类'), isFalse, reason: '与既有自定义重名');
      expect(WebDavStore.addCustomCategory('   '), isFalse, reason: '全空白等于空');
      expect(WebDavStore.addCustomCategory(''), isFalse, reason: '空串');
      expect(WebDavStore.addCustomCategory('fantasy_cultivation'), isFalse, reason: '与预设 key 重名');
      expect(WebDavStore.addCustomCategory('第二个'), isTrue);
      expect(WebDavStore.loadCustomCategories(), ['我的分类', '第二个'], reason: '顺序保留');
    });
  });

  group('书分类', () {
    test('set/get/清除（null 与空串都清）', () {
      const path = '/dav/书';
      expect(WebDavStore.categoryOf(path), isNull);
      WebDavStore.setBookCategory(path, 'wuxia_xianxia');
      expect(WebDavStore.categoryOf(path), 'wuxia_xianxia');
      WebDavStore.setBookCategory(path, '我的分类');
      expect(WebDavStore.categoryOf(path), '我的分类', reason: '后设覆盖先设');
      WebDavStore.setBookCategory(path, null);
      expect(WebDavStore.categoryOf(path), isNull);
      WebDavStore.setBookCategory(path, 'others');
      WebDavStore.setBookCategory(path, '');
      expect(WebDavStore.categoryOf(path), isNull, reason: '空串按清除处理');
    });

    test('路径 hash 关联：不同路径互不串，尾斜杠算另一本书', () {
      WebDavStore.setBookCategory('/a', 'history_military');
      WebDavStore.setBookCategory('/b', '我的分类');
      expect(WebDavStore.categoryOf('/a'), 'history_military');
      expect(WebDavStore.categoryOf('/b'), '我的分类');
      expect(WebDavStore.categoryOf('/a/'), isNull, reason: '尾斜杠是不同的键');
      expect(WebDavStore.categoryOf('/c'), isNull);
    });

    test('map 数据坏了不炸：当没有', () async {
      await SPUtils.prefs?.setString('webdav_book_category_map', '[[[');
      expect(WebDavStore.categoryOf('/a'), isNull);
    });
  });

  group('标签', () {
    test('存取保序；空列表清除；不同书互不串', () {
      const a = '/dav/书A';
      const b = '/dav/书B';
      expect(WebDavStore.tagsOf(a), isEmpty);
      WebDavStore.setBookTags(a, const ['仙侠', '热血', '慢节奏']);
      expect(WebDavStore.tagsOf(a), ['仙侠', '热血', '慢节奏']);
      WebDavStore.setBookTags(b, const ['英语学习']);
      expect(WebDavStore.tagsOf(b), ['英语学习'], reason: '另一本书的标签独立');
      expect(WebDavStore.tagsOf(a), hasLength(3), reason: '设 B 不影响 A');
      WebDavStore.setBookTags(a, const []);
      expect(WebDavStore.tagsOf(a), isEmpty, reason: '空列表 = 清除');
      expect(WebDavStore.tagsOf(b), ['英语学习']);
    });

    test('数据坏了不炸：当没有', () async {
      await SPUtils.prefs?.setString('webdav_book_tag_map', '{');
      expect(WebDavStore.tagsOf('/a'), isEmpty);
    });
  });

  group('旧版无书库前缀的分类/标签', () {
    const path = '/dav/书';

    setUp(() async {
      SharedPreferences.setMockInitialValues({
        'webdav_config': jsonEncode({
          'scheme': 'https',
          'host': 'a.example.com',
          'port': 443,
          'rootPath': '/dav',
          'username': 'u',
          'password': '',
          'rememberPassword': false,
        }),
      });
      SPUtils.prefs = await SharedPreferences.getInstance();
    });

    String legacyKey() => WebDavApi.djb2Hex(path);
    String scopedKey() => '${WebDavStore.currentScopeKey}_${legacyKey()}';

    test('旧版分类首次读到时归当前书库，旧键被搬走', () async {
      final legacy = legacyKey();
      await SPUtils.prefs?.setString('webdav_book_category_map', jsonEncode({legacy: 'wuxia_xianxia'}));

      expect(WebDavStore.categoryOf(path), 'wuxia_xianxia');
      final map = jsonDecode(SPUtils.prefs!.getString('webdav_book_category_map')!) as Map;
      expect(map[scopedKey()], 'wuxia_xianxia');
      expect(map.containsKey(legacy), isFalse, reason: '旧键已迁到当前书库，避免被其它服务器共用');
    });

    test('旧版分类的清除非得把旧键一起删，不能读时又回退出来', () async {
      final legacy = legacyKey();
      await SPUtils.prefs?.setString('webdav_book_category_map', jsonEncode({legacy: 'wuxia_xianxia'}));

      WebDavStore.setBookCategory(path, null);
      expect(WebDavStore.categoryOf(path), isNull);
      final map = jsonDecode(SPUtils.prefs!.getString('webdav_book_category_map')!) as Map;
      expect(map.containsKey(legacy), isFalse, reason: '清除必须连旧键一起删除');
    });

    test('旧版标签首次读到时归当前书库，清空后不再回退', () async {
      final legacy = legacyKey();
      await SPUtils.prefs?.setString('webdav_book_tag_map', jsonEncode({legacy: ['仙侠']}));

      expect(WebDavStore.tagsOf(path), ['仙侠']);
      final migrated = jsonDecode(SPUtils.prefs!.getString('webdav_book_tag_map')!) as Map;
      expect(migrated[scopedKey()], ['仙侠']);
      expect(migrated.containsKey(legacy), isFalse);

      await SPUtils.prefs?.setString('webdav_book_tag_map', jsonEncode({legacy: ['仙侠']}));
      WebDavStore.setBookTags(path, const []);
      expect(WebDavStore.tagsOf(path), isEmpty);
      final cleared = jsonDecode(SPUtils.prefs!.getString('webdav_book_tag_map')!) as Map;
      expect(cleared.containsKey(legacy), isFalse, reason: '清空必须连旧键一起删除');
    });
  });
}
