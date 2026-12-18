# Tasks: 鎾斁瀹屾暣鎬с€佸涔﹀簱闅旂涓庝功鏋?3 鍒楁敼閫?
**Input**: Design documents from `spec/playback-integrity-shelf-grid/`
**Prerequisites**: `spec.md`锛圲S1-US12 / FR-001~023锛夈€乣plan.md`锛圖1-D15锛?**椤圭洰鏍?*: `C:\Users\Administrator\Downloads\ipa_analysis\webdav_work\app_src`
**鍥炲綊绾㈢嚎**: 鏃㈡湁 309 娴嬭瘯涓嶅緱鍒犻櫎涓斿繀椤诲叏缁匡紱涓嶆柊澧?杩佺Щ prefs 閿紱淇濈暀 HTTP銆丄ndroid銆佽嫳鏂囥€佷簲 Tab銆佺户缁敹鍚€佺疆椤躲€佸垎绫?鏍囩銆佺瓫閫?鎼滅储銆佺紦瀛樸€佺粺璁°€佷功绛俱€佺潯鐪犮€佽烦杩囩墖澶村熬銆佸揩鎹锋寚浠?
## Format: `[ID] [P?] [Story] Description`

- **[P]**: 鍙苟琛岋紙涓嶅悓鏂囦欢銆佹棤鏈畬鎴愪緷璧栵級
- **[Story]**: US1-US12锛汼etup/Foundational/Polish/Verification 涓嶅甫鏁呬簨鏍囩
- 姣忔潯鍚簿纭枃浠惰矾寰勪笌楠屾敹瑕佺偣

## Path Conventions

- Flutter 鍗曞伐绋嬶細`lib/business/webdav/`銆乣lib/business/player/`銆乣lib/business/utils/`銆乣lib/main.dart`
- 娴嬭瘯锛歚test/webdav/`锛沬18n锛歚assets/translations/`锛汣I锛歚.github/workflows/ios_build.yml`
- 璺緞鐩稿 `app_src`

---

## Phase 1: Setup

**Purpose**: 鍩虹嚎涓庡璁″揩鐓х‘璁?
- [x] T001 鍩虹嚎纭锛氭牳瀵瑰璁″寘 SHA-256 `fdd1da2e鈥b9d90`/299 鏉＄洰/235 鏂囦欢/110 Dart 涓庡綋鍓嶆簮鐮佷竴鑷达紱鍦ㄩ」鐩牴杩愯 `flutter analyze --no-fatal-infos`銆乣flutter test`銆乣dart run tool/check_i18n.dart`銆乣dart run tool/check_encoding.dart`锛岃褰曞熀绾匡紙褰撳墠 309 娴嬭瘯銆乤nalyze 65 info 0 error/warning銆乮18n 361/361锛夛紱纭宸ヤ綔鍖哄共鍑€

---

## Phase 2: Foundational锛堥樆濉炲叏閮ㄦ晠浜嬶級

**Purpose**: 韬唤銆侀煶棰戙€佺紦瀛樸€佸惎鍔ㄨ涔夈€佸皝闈?scope 鍩哄骇

**鈿狅笍 CRITICAL**: T002-T006 瀹屾垚鍓嶄笉寰楀紑濮嬬敤鎴锋晠浜?
- [x] T002 [P] 韬唤鍩哄骇锛歚lib/business/webdav/webdav_models.dart` + `lib/business/webdav/webdav_playback.dart` 鏂板 `BookIdentity`锛坰copeKey+bookPath锛?=/hashCode锛変笌 `WebDavNowPlaying/WebDavPlayPoint/WebDavSleepStop` 鐨?scope 瀛楁锛沗nowPlaying()/currentPoint()` 杩斿洖 scope锛涙柊澧?`isPlaying(BookIdentity)` 杈呭姪锛涙棫鏁版嵁 scope 涓虹┖鏃舵寜褰撳墠閰嶇疆鍏煎
- [x] T003 [P] 闊抽婧愬崗璁熀搴э細`lib/business/webdav/webdav_audio_source.dart` 鏂板 `WebDavSourceExceptionType`锛坕nvalidRange/lengthMismatch/incomplete/versionChanged/seekUnsupported锛夈€乣WebDavSourceException`銆乣AudioSourceVersion`/`AudioWindow` 鏍￠獙楠ㄦ灦锛涗繚鎸佺幇鏈?8MB 绐楀彛涓庡叕寮€鏋勯€犵鍚?- [x] T004 [P] 缂撳瓨瀹屾暣鎬у熀搴э細`lib/business/webdav/webdav_cache_manager.dart` + `lib/business/webdav/webdav_resume.dart` 鏂板绾嚱鏁?`evaluateCacheCompleteness(expected,total,present)` 涓?`CacheCompletenessReason`锛沗planLaunch` 鏀圭敤瀹冿紱涓嶆敼鍙樼幇鏈夎皟鐢ㄦ柟杩斿洖鍊艰涔?- [x] T005 [P] 鎾斁鍚仠璇箟锛歚lib/business/utils/player_utils.dart` 鏂板 `startPlayback()`锛堥潪闃诲銆佸紓甯歌鏃ュ織/璧?errorStream锛変笌 `pauseWithResult()`锛堣繑鍥炵湡瀹炴殏鍋滅粨鏋滐級锛沗play()` 淇濇寔绛惧悕浣嗘敼涓洪潪闃诲鍚姩锛沗pause()` 淇濇寔鍏煎
- [x] T006 [P] 灏侀潰 scope 鍩哄骇锛歚lib/business/webdav/webdav_ui.dart` + `lib/business/webdav/webdav_cache_manager.dart` + `lib/business/webdav/webdav_store.dart` 涓?`BookCover`/`cachedCoverFile`/`saveCoverBytes`/澶辫触闆嗗悎/鍦ㄩ€斾换鍔″鍔犲彲閫?`scopeKey`锛堥粯璁ゅ綋鍓?scope锛夛紱鐜版湁璋冪敤鏂逛笉浼犺涓轰笉鍙?
**Checkpoint**: 鍩哄骇缂栬瘧閫氳繃锛屾棦鏈?309 娴嬭瘯涓嶅洖褰掞紙鏂拌涓烘祴璇曞悗缁ˉ榻愶級

---

## Phase 3: User Story 1 - 鎾斁椤垫樉绀哄綋鍓嶄功灏侀潰 (P1)

**Goal**: 鎾斁椤靛皝闈笌涔︽灦涓€鑷达紝鍒囦功/鍒囬泦/绂荤嚎姝ｇ‘
**Independent Test**: 鍥涚灏侀潰鏉ユ簮 + 鍒囦功 + 绂荤嚎锛屾挱鏀鹃〉鍧囨樉绀烘纭皝闈?鍗犱綅

- [x] T007 [US1] 鎾斁椤靛皝闈㈡帴鍏ワ細`lib/business/player/player_cover_info_section.dart` + `lib/business/player/player.dart` 鐢?`BookCover`锛坰cope/bookPath/config/meta/label/radius 24锛夋浛鎹?`MediaItem.artUri` 鐩磋繛锛涗粠 `MediaItem.extras` 鍙?`webdavBookPath`/`webdavScopeKey`锛屼粠 `WebDavStore.loadConfig()` 鍙栭厤缃紱鏃犲皝闈㈡樉绀哄悓娆惧崰浣嶏紱淇濈暀鍛煎惛/鏆傚仠缂╂斁鍔ㄧ敾
- [x] T008 [US1] 灏侀潰 scope 闅旂锛歚lib/business/webdav/webdav_ui.dart` 鐨?`_failed/_inflight/_file/_customRev` 涓?`didUpdateWidget` 鍏ㄩ儴鎸?`scope|bookPath` 闅旂锛沗cachedCoverFile/saveCoverBytes` 浼?scope锛沗resetFailures` 鎸?scope锛沗lib/business/webdav/webdav_cache_manager.dart` 灏侀潰璺緞鎸?scope 鍒嗙洰褰?- [x] T009 [US1] 灏侀潰娴嬭瘯锛氭柊澧?`test/webdav/webdav_cover_scope_test.dart`锛堣嚜瀹氫箟/鍒墛/鐩綍/鍗犱綅鍥涙潵婧愩€佸垏涔︽洿鏂般€乻cope 闅旂銆佸け璐ラ泦鍚堜笉涓诧級锛涙洿鏂板彈褰卞搷鐨勬挱鏀鹃〉甯冨眬娴嬭瘯锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US1 鐙珛鍙祴鈥斺€旀挱鏀鹃〉灏侀潰姝ｇ‘

---

## Phase 4: User Story 2 - 鑷姩涓嬩竴闆嗗彲闈犲嚭澹?(P1)

**Goal**: 闊抽绐楀彛鑼冨洿/闀垮害/鐗堟湰涓ユ牸鏍￠獙锛屽潖鏁版嵁瀹夊叏澶辫触
**Independent Test**: 妯℃嫙 206 瓒婄晫/鐭/ETag 鍙樺寲/寮?ETag/200 澶у亸绉伙紝鍏ㄩ儴瀹夊叏澶辫触鎴栭噸杞?
- [x] T010 [US2] 206 鑼冨洿涓庡瓧鑺傛牎楠岋細`lib/business/webdav/webdav_audio_source.dart` 鏍￠獙 start/end/total/Content-Length/瀹為檯瀛楄妭锛沞nd 涓嶅緱瓒呰姹傜獥鍙ｏ紱鐭/瓒呴暱绔嬪嵆鍏抽棴鍝嶅簲骞舵姏 `invalidRange/lengthMismatch/incomplete`锛沗_slice` 鍦?skip 鏈畬鎴?remaining>0 鏃舵姏閿?- [x] T011 [US2] 鐗堟湰閿佸畾锛氬悓鏂囦欢棣栨鍝嶅簲璁板綍寮?ETag/Last-Modified/鎬婚暱/鍐呭绫诲瀷锛涘悗缁獥鍙ｆ瘮瀵癸紱寮?ETag 涓嶄綔寮?If-Range锛涚増鏈彉鍖栨姏 `versionChanged`锛涚己澶遍獙璇佸櫒璁板綍 UNKNOWN 骞舵寜鍚岃繘绋嬪急涓€鑷村鐞嗭紱閿欒缁?errorStream 瑙﹀彂 `_recoverNow`
- [x] T012 [US2] 200 澶у亸绉讳繚鎶わ細鍚屾枃浠?`from==0` 鍏佽椤哄簭锛沗from<=2脳8MB` 鍏佽鏈夐檺璺宠繃锛涙洿澶ф姏 `seekUnsupported`锛涚綉缁滄椿鍔ㄨ秴鏃朵笌杈撳嚭鍋滄粸瓒呮椂鍒嗙锛涜姹傚甫 `Accept-Encoding: identity`
- [x] T013 [US2] 闊抽娴佹祴璇曪細鎵╁睍 `test/webdav/webdav_audio_source_window_test.dart`锛堣捣鐐归敊/缁堢偣瓒婄晫/闀垮害涓嶇/瀹為檯瀛楄妭涓嶈冻/ETag 鍙樺寲/寮?ETag/200 澶у亸绉?灏鹃儴绐楀彛锛夛紱鏂板 `test/webdav/webdav_audio_source_version_test.dart`锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US2 鐙珛鍙祴鈥斺€斿潖鏁版嵁涓嶅啀闈欓粯鎾斁

---

## Phase 5: User Story 3 - 鎾斁涓垏鎹功绫嶅繀椤诲彲闈?(P1)

**Goal**: 鍒囦功褰诲簳鍋滄鏃ч槦鍒?鏃у姞杞斤紝鏈€鍚庨€夋嫨鐢熸晥锛屾棤闇€閲嶅惎
**Independent Test**: 鎾斁 A 绔嬪嵆鐐?B銆佸揩閫?A鈫払鈫扖銆佸姞杞戒腑鍒囦功銆佸け璐ラ噸璇?
- [x] T014 [US3] 鍒囦功鍔犺浇浜掓枼锛歚lib/business/webdav/webdav_playback.dart` 鐨?`_load` 鍦?`setAudioSources` 鍓嶆樉寮忓仠姝?娓呯┖鏃ф挱鏀炬€侊紙甯﹁秴鏃讹級锛沗play()` 閫掑 generation銆佹棫鍔犺浇涓柇锛沗_loading` 鍙褰撳墠浠ｇ敓鏁堬紱`_gate` 浠诲姟寮€濮?缁撴潫澶嶆煡 generation锛沗setAudioSources` 澶辫触娓呯悊鍗婅闃熷垪
- [x] T015 [US3] 闈為樆濉炲惎鍔ㄦ帴绾匡細`lib/business/webdav/webdav_book_detail_page.dart`銆乣lib/business/webdav/webdav_playback.dart`銆乣lib/business/player/player.dart`銆乣lib/business/webdav/webdav_ui.dart`銆乣lib/main.dart` 涓挱鏀?鎭㈠/閫夐泦/杩蜂綘鏉℃敼璋?`PlayerUtils.startPlayback()`锛沗replayFromStart`/`restartFromSleepStop` 涓嶅啀绛夊緟鎾斁缁撴潫
- [x] T016 [US3] 鍒囦功娴嬭瘯锛氭柊澧?`test/webdav/webdav_playback_switch_test.dart`锛圓鈫払銆佸揩閫?A鈫払鈫扖銆佸姞杞戒腑鍒囦功銆佹棫鍔犺浇杩熷埌涓嶈鐩栥€佸け璐ュ彲閲嶈瘯銆佸垏涔﹀悗鏆傚仠/鍒囬泦锛夛紱杩愯鐩稿叧娴嬭瘯鍏ㄧ豢

**Checkpoint**: US3 鐙珛鍙祴鈥斺€斿垏涔﹀彲闈?
---

## Phase 6: User Story 4 - 涔︽灦 3 鍒椾笖绉婚櫎涔︽牸鎾斁閿?(P1)

**Goal**: 3 鍒椾功鏍笺€佹棤涔︽牸鎾斁閿€佺户缁敹鍚挱鏀鹃挳淇濈暀
**Independent Test**: 3 鍒楀竷灞€銆佹棤 `book_play_` 閿€佺偣涔︽牸杩涜鎯呫€佺疆椤?鍒嗚妭/绛涢€?鎼滅储姝ｅ父銆?.3 鍊嶅瓧鍙蜂笉婧㈠嚭

- [x] T017 [US4] 涔︽牸鏀?3 鍒楋細`lib/business/webdav/webdav_library_page.dart` 鏂板 `_BookGridTile`锛?:4 灏侀潰 + 涔﹀悕 + 浣滆€?鐘舵€?+ 鏄熸爣/鎾斁涓?杩涘害/绂荤嚎瑙掓爣锛屾棤鎾斁鎸夐挳锛夛紱鎵€鏈?SliverGrid锛堢疆椤?鏈疆椤?鍒嗚妭/鎼滅储缁撴灉锛夌粺涓€ 3 鍒楀鎵橈紱`mainAxisExtent` 闅?`textScaler` 璁＄畻
- [x] T018 [US4] 涔︽灦鍏煎锛氬悓鏂囦欢绉婚櫎 `_BookTile.onPlay` 涓?`book_play_` 閿紱淇濈暀缁х画鏀跺惉鍗＄墖鎾斁閽€侀暱鎸夎彍鍗曘€佺偣鍑昏繘璇︽儏銆佺瓫閫?鎼滅储/鎺掑簭/缃《/鍒嗚妭/绌烘€?绂荤嚎鎻愮ず锛? 鍒椾笅闀夸功鍚?浣滆€呮埅鏂笌 1.3 鍊嶅瓧鍙蜂笉婧㈠嚭
- [x] T019 [US4] 涔︽灦娴嬭瘯锛氭洿鏂?`test/webdav/webdav_shelf_row_test.dart` 涓?3 鍒楁柇瑷€锛堝墠 3 涓悓涓€琛屻€佺 4 涓笅涓€琛屻€佹棤鎾斁閿€佸皝闈?3:4銆佺偣涔︽牸杩涜鎯呫€侀暱鎸夐潰鏉匡級锛涙洿鏂?`test/webdav/webdav_mini_player_layout_test.dart` 涓?`webdav_shelf_sections_test.dart` 鍙楀奖鍝嶆柇瑷€锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US4 鐙珛鍙祴鈥斺€斾功鏋?3 鍒楁棤涔︽牸鎾斁閿?
---

## Phase 7: User Story 5 - 缂撳瓨瀹屾暣鎬т笉鍙閮ㄥ垎鍒楄〃鍐掑厖 (P1)

**Goal**: expected 鏁伴噺==total銆佹棤閲嶅銆佸叏瀛樺湪銆侀潪闆讹紱绂荤嚎绂佹鏁存湰缂撳瓨
**Independent Test**: 100 闆嗗彧缂撳瓨 10銆乪xpected=10/total=100銆侀噸澶嶈矾寰勩€? 瀛楄妭銆佺绾挎暣鏈紦瀛?
- [x] T020 [US5] Manifest/鍚姩瀹屾暣鎬э細`lib/business/webdav/webdav_cache_manager.dart` + `lib/business/webdav/webdav_resume.dart` 鐨?`_reconcile`/`cacheSnapshot`/`cachedManifestCountOf`/`listCachedBooks`/`planLaunch` 鍏ㄩ儴鏀圭敤 `evaluateCacheCompleteness`锛沗complete` 蹇呴』瑕佹眰 expected.length==total銆佹棤閲嶅銆佸叏瀛樺湪銆侀潪闆讹紱`planLaunch` 涓嶅啀鐩蹭俊 `complete=true`锛屽悓鏃舵牳瀵?total 涓?cached 鏁伴噺
- [x] T021 [US5] 绂荤嚎鏁存湰缂撳瓨瀹堝崼锛歚lib/business/webdav/webdav_book_detail_page.dart` 鐨?`_cacheWholeBook` 鍦?`_offline`/`_truncated`/闈炴潈濞佸垪琛ㄦ椂绂佹鎻愪氦骞舵彁绀鸿仈缃戯紱`lib/business/webdav/webdav_cache_manager.dart` 鐨?`downloadBook` 澧炲姞 `authoritativeList` 鍙傛暟锛岄潪鏉冨▉鍒楄〃涓嶅緱鍐欐垚瀹屾暣 expected/total
- [x] T022 [US5] 缂撳瓨瀹屾暣鎬ф祴璇曪細鏂板 `test/webdav/webdav_cache_completeness_test.dart`锛?0/100銆乪xpected 閲嶅銆? 瀛楄妭銆佸叏瀛樺湪銆佺绾夸笂浼犲畧鍗€乸lanLaunch 閮ㄥ垎缂撳瓨锛夛紱鏇存柊 `webdav_cache_safety_test.dart` 濡傞渶锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US5 鐙珛鍙祴鈥斺€旈儴鍒嗙紦瀛樹笉鍐嶅啋鍏呮暣鏈?
---

## Phase 8: User Story 6 - 缁紶涓庣紦瀛樼増鏈姸鎬佹槑纭?(P1)

**Goal**: 楠岃瘉鍣ㄧ姸鎬佹満锛沄ALID/STALE/UNKNOWN/INVALID锛涘悓澶у皬涓嶈瘉鏄庡悓鍐呭
**Independent Test**: ETag 鏃犫啋鏈夈€丒Tag 鍙樺寲銆佸弻鏂规棤楠岃瘉鍣ㄥ悓杩涚▼/璺ㄨ繘绋嬨€佸悓澶у皬鍐呭鍙樺寲銆佽繘搴︿笉鎻愬墠 100%

- [X] T023 [US6] 缁紶楠岃瘉鍣細`lib/business/webdav/webdav_cache_manager.dart` 鐨?`_writePartMeta/_readPartMeta/_partVersionMatches` 澧炲姞 `validatorType/version`锛涚姸鎬佹満锛氱浉鍚岀画浼犮€佷笉鍚岄噸涓嬨€佸綋鍓嶆湁/娈嬬墖鏃犻噸涓嬨€佸弻鏂规棤浠呭悓杩涚▼锛涘急 ETag 涓嶄綔寮哄尮閰?- [X] T024 [US6] 缂撳瓨鐗堟湰鐘舵€侊細鍚屾枃浠?`_sameAsListed` 杩斿洖 VALID/STALE/UNKNOWN/INVALID锛涘悓澶у皬涓嶈瘉鏄庡悓鍐呭锛沗_primeProgress`/`done` 鍙粺璁?valid锛涗换鍔″悎骞舵寜璺緞闆嗗悎涓?authoritativeList锛宲riority index 鎸夎矾寰勯噸鏄犲皠
- [X] T025 [US6] 缁紶/鐗堟湰娴嬭瘯锛氭柊澧?`test/webdav/webdav_resume_version_test.dart`锛圗Tag 鏃犫啋鏈?鍙樺寲/鍙屾柟鏃犲悓杩涚▼/璺ㄨ繘绋?鍚屽ぇ灏忓彉鍖?杩涘害 valid-only/浠诲姟鍚堝苟锛夛紱杩愯鐩稿叧娴嬭瘯鍏ㄧ豢

**Checkpoint**: US6 鐙珛鍙祴鈥斺€旂画浼犱笉鎷肩増鏈€佽繘搴︿笉鎻愬墠瀹屾垚

---

## Phase 9: User Story 7 - 澶氭湇鍔″櫒韬唤闅旂 (P1)

**Goal**: 鎵€鏈夊綋鍓嶄功鍒ゆ柇鐢?BookIdentity锛涙挱鏀?杩涘害/缁熻/灏侀潰/鐫＄湢涓嶄覆
**Independent Test**: A/B 鍚岃矾寰勫悓闆嗘暟锛岃鎯呫€佷功鏋躲€佹枃浠跺す銆佺潯鐪犮€佺粺璁°€佸皝闈㈠叏閮ㄤ娇鐢ㄦ纭?scope

- [X] T026 [US7] 椤甸潰韬唤鎺ョ嚎锛歚lib/business/webdav/webdav_book_detail_page.dart`銆乣webdav_library_page.dart`銆乣webdav_folder_browse_page.dart`銆乣webdav_cache_manage_page.dart`銆乣lib/business/player/player_bookmark_sheet.dart` 鐨?`nowPlaying()?.bookPath`/`sleepStopOf`/`_isThisBookLoaded`/楂樹寒/鍒犻櫎璀﹀憡/閲嶇疆杩涘害鍏ㄩ儴鏀圭敤 `BookIdentity`
- [X] T027 [US7] 鎾斁/缁熻韬唤锛歚lib/business/webdav/webdav_playback.dart` 鐨?`resetProgress/restartFromSleepStop/sleepStopOf/trackState/_upgradePartial` 涓?`lib/business/webdav/webdav_listen_log.dart` 鐨?`_seg` 浣跨敤 scope锛沗WebDavSleepStop` 淇濆瓨 scope锛沗_syncScope` 鏃剁粨绠楁棫娈?- [X] T028 [US7] 澶氭湇鍔″櫒娴嬭瘯锛氭柊澧?`test/webdav/webdav_book_identity_test.dart`锛堝悓璺緞鍚岄泦鏁颁笉鍚?scope锛氳鎯呭姞杞姐€佸揩閫熼€夐泦銆侀噸缃繘搴︺€佺潯鐪犳仮澶嶃€佺粺璁℃銆佸皝闈㈤殧绂伙級锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US7 鐙珛鍙祴鈥斺€斾笉涓叉湇鍔″櫒

---

## Phase 10: User Story 8 - 鎾斁鍚姩涓嶉樆濉炪€佸崌绾т笉绔炴€?(P1)

**Goal**: 鎾斁鍚姩绔嬪嵆杩斿洖锛沠lush 鍚庡鏌?generation锛涗娇鐢ㄦ渶鏂版枃浠跺厓鏁版嵁
**Independent Test**: 鐐规挱鏀?閫夐泦绔嬪嵆鍝嶅簲锛沠lush 鏈熼棿鍒囦功涓嶈鐩栵紱鍗囩骇鍚?ETag/澶у皬鏈€鏂?
- [X] T029 [US8] 鍗囩骇绔炴€侊細`lib/business/webdav/webdav_playback.dart` 鐨?`_upgradePartial` 鍦?`flush()` 鍚庡鏌?`generation != _generation || !_partial || _loading`锛沵arkComplete 涓庡畬鏁村崌绾ч兘浣跨敤 `playlist.files`锛堥潪鏃?`_files`锛夛紱淇濈暀褰撳墠鏂囦欢/浣嶇疆/autoPlay/partial
- [X] T030 [US8] 鍗囩骇娴嬭瘯锛氭柊澧?`test/webdav/webdav_upgrade_partial_test.dart`锛坒lush 鏈熼棿鍒囦功/鏆傚仠/鍒囬泦銆丒Tag 鏇存柊鍚庡崌绾с€佸崌绾у悗璺緞/鏁伴噺/partial/濯掍綋鍏冩暟鎹級锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US8 鐙珛鍙祴鈥斺€斿崌绾т笉瑕嗙洊鐢ㄦ埛鎿嶄綔

---

## Phase 11: User Story 9 - 閰嶇疆涓庡瘑鐮佷簨鍔?(P1)

**Goal**: 閰嶇疆/瀵嗙爜涓€鑷达紝澶辫触鍥炴粴锛屼笉涓叉湇鍔″櫒瀵嗙爜
**Independent Test**: 閰嶇疆鍐欏け璐?鍑嵁鍐欏け璐?鍒犻櫎澶辫触锛屾棫閰嶇疆涓庢棫瀵嗙爜淇濇寔

- [X] T031 [US9] 淇濆瓨浜嬪姟锛歚lib/business/webdav/webdav_store.dart` 鐨?`saveConfig` 璇诲彇鏃ч厤缃?鏃у嚟鎹紱鍏堝啓鏂板嚟鎹啀鍐欓厤缃紱閰嶇疆澶辫触鎭㈠鏃у嚟鎹笌 `_sessionPassword`锛涘嚟鎹け璐ヤ笉鍐欓厤缃紱revision 浠呮垚鍔熷悗閫掑
- [X] T032 [US9] 鏂紑浜嬪姟锛氬悓鏂囦欢 `clearConfig` 鍏堝垹閰嶇疆锛屾垚鍔熷悗鍐嶆竻瀹夊叏瀛樺偍涓?`_sessionPassword`锛涘垹闄ゅけ璐ヤ繚鐣欎細璇濓紱`lastConfigDeleteFailed/lastCredentialCleanupFailed` 璇箟淇濇寔
- [X] T033 [US9] 閰嶇疆浜嬪姟娴嬭瘯锛氭柊澧?`test/webdav/webdav_config_transaction_test.dart`锛堥厤缃啓澶辫触鍥炴粴銆佸嚟鎹啓澶辫触涓嶅啓閰嶇疆銆佸垹闄ゅけ璐ヤ繚鐣欐棫浼氳瘽銆佹垚鍔熶繚瀛樻柊瀵嗙爜銆佹棫鏈嶅姟鍣ㄤ笉鎷垮埌鏂板瘑鐮侊級锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US9 鐙珛鍙祴鈥斺€旈厤缃簨鍔′竴鑷?
---

## Phase 12: User Story 10 - 鐫＄湢杈圭晫涓庢仮澶?(P1)

**Goal**: 璁板綍鍒囬泦鍓嶄笂涓€闆嗭紱鏆傚仠澶辫触涓嶈褰曪紱鎭㈠澶辫触杩斿洖 false 涓斾繚鐣欒褰?**Independent Test**: 绔犺妭缁撴潫瀹氭椂璁板綍涓婁竴闆嗐€佹殏鍋滃け璐ヤ笉鍐欍€佹仮澶嶅け璐ヨ繑鍥?false銆佽法 scope 涓嶅鐢?
- [X] T034 [US10] 瀹氭椂杈圭晫锛歚lib/business/webdav/webdav_sleep_timer.dart` 缁存姢鏈€杩?position/index 蹇収锛沗currentIndexStream` 鍒囬泦鏃剁敤蹇収璁板綍涓婁竴闆嗭紱`_firePause` 浣跨敤 `PlayerUtils.pauseWithResult()`锛屾垚鍔熸墠 `_recordStop`锛沗_recordStop` 浣跨敤蹇収骞跺啓 scope
- [X] T035 [US10] 鐫＄湢鎭㈠锛歚lib/business/webdav/webdav_playback.dart` 鐨?`restartFromSleepStop` 鐢?BookIdentity 姣旇緝銆佽褰?generation銆佺綉缁滆姹傚悗澶嶆煡銆佸け璐ヨ繑鍥?false 骞朵繚鐣欒褰曘€佹垚鍔熸墠娓呴櫎锛沗seekTo` 澶辫触杩斿洖澶辫触
- [X] T036 [US10] 鐫＄湢娴嬭瘯锛氭柊澧?`test/webdav/webdav_sleep_boundary_test.dart`锛堢珷鑺傜粨鏉熻褰曚笂涓€闆嗐€佹殏鍋滃け璐ヤ笉鍐欍€佹仮澶嶅け璐?false銆佽法 scope銆乬eneration 鍒囨崲锛夛紱鏇存柊 `webdav_skip`/`webdav_lifecycle` 鍙楀奖鍝嶆柇瑷€锛涜繍琛岀浉鍏虫祴璇曞叏缁?
**Checkpoint**: US10 鐙珛鍙祴鈥斺€旂潯鐪犺竟鐣?鎭㈠姝ｇ‘

---

## Phase 13: Polish锛堣法鏁呬簨鏀跺熬锛?
**Purpose**: 娓呯悊銆佹枃妗ｃ€佸叏閲忓洖褰?
- [X] T037 鍏ㄥ眬韬唤/鍚姩璇箟娓呯悊锛氭绱?`lib/` 娈嬬暀 `nowPlaying()?.bookPath`/`now.bookPath` 浠呰矾寰勫垽鏂€乣await PlayerUtils.play()`銆乣player.play()` 鐩存帴 await銆佹棤 scope 鐨勫皝闈?缂撳瓨 key锛涚粺涓€鏀圭敤 BookIdentity/startPlayback/scope API锛涙洿鏂拌繃鏈熸敞閲?- [X] T038 [P] 鏂囨。涓?i18n锛氬鏂板鈥滄湇鍔″櫒涓嶆敮鎸侀珮鏁堝畾浣?闇€瑕佽仈缃戣幏鍙栧畬鏁寸洰褰曗€濈瓑鏂囨锛屽啓鍏?`assets/translations/zh-CN.json` 涓?`en-US.json`锛涙洿鏂?`README.md` 涔︽灦 3 鍒椼€佹棤涔︽牸鎾斁閿€佸悓涓€鏈功灏侀潰銆佹挱鏀惧彲闈犳€ц鏄?- [X] T039 鍏ㄩ噺鏈湴鍥炲綊锛歚flutter analyze --no-fatal-infos`锛? error/0 warning锛夈€乣flutter test`锛堟棦鏈?309 + 鏂板鍏ㄧ豢锛夈€乣dart run tool/check_i18n.dart`銆乣dart run tool/check_encoding.dart`锛涗慨澶嶅叏閮ㄥ洖褰掑苟璁板綍璁℃暟

---

## Phase 14: Verification锛?0 杞繁搴﹁嚜妫€ + CI 鍑哄寘锛?
<!-- verification_scope: build-only -->

**Purpose**: 20 杞负涓婇檺閫愯疆鑷锛涜繛缁?2 杞棤鏂伴棶棰樺彲鎻愬墠鏀舵暃锛涙渶缁堟帹閫?CI 鍑?APK/IPA锛堜笉寤?Release锛?
- [x] T040 鑷绗?1 杞細`flutter analyze --no-fatal-infos` + `flutter test` 鍏ㄩ噺锛涚‘璁ゅ熀绾跨豢锛涜褰?`self-check-log.md`
- [x] T041 鑷绗?2 杞細闊抽 206 鑼冨洿/缁堢偣/鎬婚暱/Content-Length/瀹為檯瀛楄妭瀹℃煡 + `webdav_audio_source_window_test.dart`/`webdav_audio_source_version_test.dart`
- [x] T042 鑷绗?3 杞細闊抽鐗堟湰閿佸畾/寮?ETag/缂哄け楠岃瘉鍣?ETag 鍙樺寲瀹℃煡 + 瀵瑰簲娴嬭瘯
- [x] T043 鑷绗?4 杞細鍒囦功/鍔犺浇涓柇/generation/_gate/_loading 瀹℃煡 + `webdav_playback_switch_test.dart`
- [x] T044 鑷绗?5 杞細鎾斁鍚姩闈為樆濉?鏆傚仠缁撴灉/璇︽儏蹇€熼€夐泦/鐫＄湢鎭㈠瀹℃煡 + 鐩稿叧娴嬭瘯
- [x] T045 鑷绗?6 杞細鎾斁椤靛皝闈㈠洓鏉ユ簮/鍒囦功鏇存柊/绂荤嚎灏侀潰/scope 闅旂瀹℃煡 + `webdav_cover_scope_test.dart`
- [x] T046 鑷绗?7 杞細缂撳瓨瀹屾暣鎬?expected/total/閲嶅/0 瀛楄妭/绂荤嚎鏁存湰缂撳瓨瀹℃煡 + `webdav_cache_completeness_test.dart`
- [x] T047 鑷绗?8 杞細Manifest 鍐欏叆/鍘熷瓙鏇挎崲/reconcile/cachedManifestCountOf/listCachedBooks 瀹℃煡 + 鐩稿叧娴嬭瘯
- [x] T048 鑷绗?9 杞細缁紶楠岃瘉鍣ㄧ姸鎬佹満/.meta/寮?ETag/鍚岃繘绋嬪鏌?+ `webdav_resume_version_test.dart`
- [x] T049 鑷绗?10 杞細缂撳瓨鐗堟湰 VALID/STALE/UNKNOWN/INVALID/杩涘害 done/浠诲姟鍚堝苟瀹℃煡 + 鐩稿叧娴嬭瘯
- [x] T050 鑷绗?11 杞細澶氭湇鍔″櫒 BookIdentity 鍏ㄩ噺 grep锛堣鎯?涔︽灦/鏂囦欢澶?缂撳瓨/鐫＄湢/缁熻/灏侀潰/鏈€杩戞挱鏀撅級+ `webdav_book_identity_test.dart`
- [x] T051 鑷绗?12 杞細`_upgradePartial` 绔炴€?鏈€鏂版枃浠跺厓鏁版嵁瀹℃煡 + `webdav_upgrade_partial_test.dart`
- [x] T052 鑷绗?13 杞細鐫＄湢瀹氭椂蹇収/鏆傚仠澶辫触/鎭㈠ generation/杩斿洖 false 瀹℃煡 + `webdav_sleep_boundary_test.dart`
- [x] T053 鑷绗?14 杞細閰嶇疆/瀵嗙爜浜嬪姟/娓呴櫎澶辫触/鍥炴粴瀹℃煡 + `webdav_config_transaction_test.dart`
- [x] T054 鑷绗?15 杞細涔︽灦 3 鍒?鏃犱功鏍兼挱鏀鹃敭/1.3 鍊嶅瓧鍙?缃《/鍒嗚妭/绛涢€?鎼滅储瀹℃煡 + 涔︽灦娴嬭瘯
- [x] T055 鑷绗?16 杞細`flutter test` 鍏ㄩ噺杩炶窇 2 娆℃鏌?flake锛涗慨澶嶆墍鏈夊伓鍙戝け璐ワ紙鍚?cache/replay 鏃跺簭锛?- [x] T056 鑷绗?17 杞細`flutter analyze --no-fatal-infos` + i18n/encoding + 纭紪鐮侀鑹?璺緞浠呮瘮杈?鏈敤 import 娓呯悊
- [x] T057 鑷绗?18 杞細鍏ㄩ噺娴嬭瘯 + 鍏抽敭娴嬭瘯瀛愰泦澶嶈窇锛涢€愰」鏍稿瀹¤ P1-1~13 楠屾敹鍦烘櫙
- [x] T058 鑷绗?19 杞細鍏ㄩ噺 analyze/test锛涚‘璁ゆ棤 error/warning銆佹棤鏂板 P1 闂锛涜褰曞墿浣欓闄?- [x] T059 鑷绗?20 杞細鏈€缁?clean pass锛堣嫢绗?18/19 杞繛缁棤鏂伴棶棰樺彲鎻愬墠鏀舵暃锛夛紱纭 309+ 娴嬭瘯鍏ㄧ豢銆乮18n/encoding 閫氳繃
- [ ] T060 鏈€缁堟湰鍦板洖褰掞細`flutter analyze --no-fatal-infos` + `flutter test` + `dart run tool/check_i18n.dart` + `dart run tool/check_encoding.dart`锛涚‘璁ゆ棤鏈彁浜ゆ剰澶栨枃浠?- [ ] T061 鎺ㄩ€佷笌 CI锛氭彁浜わ紙璇箟鍖栧垎缁勶級銆佹帹閫?`origin/main`锛堟棤 `[skip ci]`锛夈€乣gh run` 鐩戞帶 analyze/test/i18n/encoding/APK/鏈鍚?IPA 鍏ㄧ豢锛涘け璐ュ畾浣嶄慨澶嶉噸鎺紱涓嶅缓 tag/Release
- [ ] T062 浜や粯鎶ュ憡锛氭渶缁?commit/run id/APK/IPA artifact 澶у皬锛?0 杞嚜妫€鎽樿锛涚‘璁?HTTP/Android/鑻辨枃/鏃㈡湁鍔熻兘淇濈暀銆佹棤鏂板 prefs 閿€佹棤 Release/tag

---

## Dependencies & Execution Order

### Phase Dependencies

- **Setup (Phase 1)**: 绔嬪嵆寮€濮?- **Foundational (Phase 2)**: 渚濊禆 Setup锛汿002-T006 闃诲鍏ㄩ儴鏁呬簨
- **User Stories (Phase 3-12)**: 渚濊禆 Foundational锛涙寜 US1鈫扷S10 椤哄簭鎺ㄨ繘锛圥1 鍏ㄩ儴锛?- **Polish (Phase 13)**: 渚濊禆鍏ㄩ儴鏁呬簨
- **Verification (Phase 14)**: 渚濊禆 Polish锛汿040鈫扵059 椤哄簭鎵ц锛孴060-T062 鏀跺熬

### 馃搳 Dependency Graph

```mermaid
graph TD
  T001 --> T002
  T001 --> T003
  T001 --> T004
  T001 --> T005
  T001 --> T006
  T002 --> T007
  T006 --> T007
  T007 --> T008
  T008 --> T009
  T003 --> T010
  T010 --> T011
  T011 --> T012
  T012 --> T013
  T002 --> T014
  T005 --> T015
  T014 --> T015
  T015 --> T016
  T006 --> T017
  T017 --> T018
  T018 --> T019
  T004 --> T020
  T020 --> T021
  T021 --> T022
  T003 --> T023
  T023 --> T024
  T024 --> T025
  T002 --> T026
  T002 --> T027
  T026 --> T028
  T027 --> T028
  T005 --> T029
  T029 --> T030
  T002 --> T031
  T031 --> T032
  T032 --> T033
  T002 --> T034
  T005 --> T034
  T034 --> T035
  T035 --> T036
  T009 --> T037
  T013 --> T037
  T016 --> T037
  T019 --> T037
  T022 --> T037
  T025 --> T037
  T028 --> T037
  T030 --> T037
  T033 --> T037
  T036 --> T037
  T037 --> T038
  T037 --> T039
  T039 --> T040
  T040 --> T041
  T041 --> T042
  T042 --> T043
  T043 --> T044
  T044 --> T045
  T045 --> T046
  T046 --> T047
  T047 --> T048
  T048 --> T049
  T049 --> T050
  T050 --> T051
  T051 --> T052
  T052 --> T053
  T053 --> T054
  T054 --> T055
  T055 --> T056
  T056 --> T057
  T057 --> T058
  T058 --> T059
  T059 --> T060
  T060 --> T061
  T061 --> T062
```

### 鈿?Parallel Execution Guide

| Phase | Tasks | Required Files | Execution Notes |
|---|---|---|---|
| Foundational | T002-T006 | models/playback/audio_source/cache_manager/resume/player_utils/ui/store | 涓嶅悓鏂囦欢鍙苟琛岋紱T004 涓?T006 閮界 cache_manager锛屽缓璁覆琛?|
| US1 | T007鈫扵008鈫扵009 | player_cover/player/ui/cache_manager/store/娴嬭瘯 | 鍚?UI 鏂囦欢涓茶 |
| US2 | T010鈫扵011鈫扵012鈫扵013 | audio_source/娴嬭瘯 | 鍚屾枃浠朵弗鏍间覆琛?|
| US3 | T014鈫扵015鈫扵016 | playback/detail/player/ui/main/娴嬭瘯 | 鍚屾挱鏀鹃摼璺覆琛?|
| US4 | T017鈫扵018鈫扵019 | library_page/娴嬭瘯 | 鍚屾枃浠朵覆琛?|
| US5 | T020鈫扵021鈫扵022 | cache_manager/resume/detail/娴嬭瘯 | 鍚岀紦瀛橀摼璺覆琛?|
| US6 | T023鈫扵024鈫扵025 | cache_manager/娴嬭瘯 | 鍚屾枃浠朵覆琛?|
| US7 | T026/T027鈫扵028 | 澶氶〉闈?playback/listen_log/models/娴嬭瘯 | T026/T027 涓嶅悓鏂囦欢鍙苟琛?|
| US8 | T029鈫扵030 | playback/娴嬭瘯 | 鍚屾枃浠朵覆琛?|
| US9 | T031鈫扵032鈫扵033 | store/娴嬭瘯 | 鍚屾枃浠朵覆琛?|
| US10 | T034/T035鈫扵036 | sleep_timer/playback/娴嬭瘯 | T034/T035 涓嶅悓鏂囦欢鍙苟琛?|
| Polish | T037/T038鈫扵039 | 鍏ㄤ粨搴?README/translations | T038 鍙笌 T037 骞惰锛汿039 鏈€鍚?|
| Verification | T040-T059 椤哄簭锛孴060-T062 鏀跺熬 | 鍏ㄤ粨搴?CI | 姣忚疆璁板綍 `self-check-log.md`锛涜繛缁?2 杞?clean 鍙彁鍓嶆敹鏁?|

## Parallel Example: Foundational

```text
# 涓嶅悓鏂囦欢锛屽彲骞惰锛?Task T002: BookIdentity + scope 瀛楁锛坵ebdav_models.dart / webdav_playback.dart锛?Task T003: 闊抽婧愬紓甯?鐗堟湰/绐楀彛鏍￠獙楠ㄦ灦锛坵ebdav_audio_source.dart锛?Task T004: 缂撳瓨瀹屾暣鎬х函鍑芥暟锛坵ebdav_cache_manager.dart / webdav_resume.dart锛?Task T005: PlayerUtils startPlayback/pauseWithResult锛坧layer_utils.dart锛?Task T006: BookCover/灏侀潰缂撳瓨 scope锛坵ebdav_ui.dart / webdav_cache_manager.dart / webdav_store.dart锛?
# 涓茶寤鸿锛?T004 鈫?T006锛堥兘鏀?webdav_cache_manager.dart锛岄伩鍏嶅苟琛屽啿绐侊級
```

## Implementation Strategy

### MVP First锛圥1 鎾斁閾捐矾锛?1. T001-T006 鍩哄骇
2. US1 灏侀潰 + US2 闊抽 + US3 鍒囦功
3. **STOP and VALIDATE**锛氬皝闈?鑷姩涓嬩竴闆?鍒囦功涓夋潯閾捐矾娴嬭瘯鍏ㄧ豢
4. 鍐嶆帹杩?US4-US10

### Incremental Delivery
1. 鍩哄骇 鈫?鎾斁閾捐矾锛圲S1-US3锛?2. 涔︽灦 3 鍒楋紙US4锛?3. 缂撳瓨瀹屾暣鎬?缁紶锛圲S5-US6锛?4. 澶氭湇鍔″櫒/鍗囩骇/閰嶇疆/鐫＄湢锛圲S7-US10锛?5. Polish 鈫?20 杞嚜妫€ 鈫?CI 鍑哄寘

## Notes

- **鎬讳换鍔℃暟**: 62锛圱001-T062锛夛紱鍒嗗竷锛歋etup 1 路 Foundational 5 路 US1 3 路 US2 4 路 US3 3 路 US4 3 路 US5 3 路 US6 3 路 US7 3 路 US8 2 路 US9 3 路 US10 3 路 Polish 3 路 Verification 23
- **鍙敼蹇呰鑼冨洿**: 涓嶅垹 HTTP/Android/鑻辨枃/鏃㈡湁鍔熻兘锛涗笉鏂板/杩佺Щ prefs 閿紱闊抽绐楀彛浠?8MB
- **娴嬭瘯**: 鏃㈡湁 309 涓嶅緱鍒犻櫎锛涙柊澧炶鐩栧璁?P1 鍦烘櫙锛涗功鏋舵祴璇曚粠绾靛悜琛屾敼涓?3 鍒?- **璋冪敤绾﹀畾**: 鎾斁鍚姩缁熶竴璧?`PlayerUtils.startPlayback()`锛涙殏鍋滈渶瑕佺粨鏋滄椂璧?`pauseWithResult()`锛涜韩浠界粺涓€ `BookIdentity`
- **20 杞嚜妫€**: 姣忚疆 analyze + 娴嬭瘯 + 鎸囧畾闈欐€佸鏌?+ 淇锛涜繛缁?2 杞棤鏂伴棶棰樺彲鎻愬墠鏀舵暃锛沗self-check-log.md` 鐣欒瘉
- **楠岃瘉鑼冨洿**: build-only锛涙湰鏈烘棤 Android SDK/绉诲姩璁惧锛孉PK/IPA 鐢?CI 鐢熸垚

