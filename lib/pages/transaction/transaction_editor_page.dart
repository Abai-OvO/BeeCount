import 'dart:async';
import 'dart:io';

import '../shared/scaffold/widgets/page_scaffold.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/services.dart';
import 'package:beecount_ui/beecount_ui.dart';
import 'package:beecount_business_ui/beecount_business_ui.dart';

import '../../l10n/app_localizations.dart';
import '../../providers.dart';
import '../../data/db.dart';
import '../../data/repositories/local/local_repository.dart';
import '../../utils/shared_ledger_picker_filter.dart';
import 'recording/bindings/amount_editor_sheet.dart';
import 'recording/bindings/transfer_form.dart';
import 'recording/bindings/recording_category_section.dart';
import 'recording/bindings/recording_save.dart';
import '../../utils/smart_account_by_category.dart';

/// 交易编辑器页面
/// 支持创建/编辑收入、支出和转账记录
class TransactionEditorPage extends ConsumerStatefulWidget {
  final bool isCopy;
  final String initialKind; // 'expense', 'income', or 'transfer'
  // Retained for existing callers; recording now opens the full editor.
  final bool quickAdd;

  final int? initialCategoryId;
  final String? initialNote; // 用于金额输入弹窗回填备注
  final double? initialAmount;
  final DateTime? initialDate;
  final int? editingTransactionId;
  final int? initialAccountId;
  final int? initialToAccountId; // 转账时的目标账户
  final List<int>? initialTagIds; // 初始标签ID列表
  final bool initialExcludeFromStats; // 不计入收支，编辑模式回显
  final bool initialExcludeFromBudget; // 不计入预算，编辑模式回显
  // v30 多币种编辑回显(推隐含汇率用)
  final String? initialCurrencyCode;
  final double? initialNativeAmount;

  /// 新建交易时预填的待保存附件（如 AI 任务中心暂存的原图凭证）。
  final List<File>? initialAttachments;

  /// 顶部可选溯源提示条（如 AI 语音原文或原始凭证快捷预览条）。
  final Widget? topBanner;

  /// 新建/保存成功后的异步回执（供 AI 任务中心将草稿原子标记为已确认）。
  final Future<void> Function(
    int transactionId, {
    required String kind,
    required double amount,
    required String? categoryName,
    required int? accountId,
    required String? note,
    required int ledgerId,
  })? onTransactionSaved;

  const TransactionEditorPage({
    super.key,
    this.isCopy = false,
    required this.initialKind,
    this.quickAdd = false,
    this.initialCategoryId,
    this.initialNote,
    this.initialAmount,
    this.initialDate,
    this.editingTransactionId,
    this.initialAccountId,
    this.initialToAccountId,
    this.initialTagIds,
    this.initialExcludeFromStats = false,
    this.initialExcludeFromBudget = false,
    this.initialCurrencyCode,
    this.initialNativeAmount,
    this.initialAttachments,
    this.topBanner,
    this.onTransactionSaved,
  });

  /// Reuse business fields only; saving takes the normal creation path.
  factory TransactionEditorPage.copy({
    required Transaction source,
    required List<int> tagIds,
    DateTime? now,
  }) =>
      TransactionEditorPage(
        isCopy: true,
        initialKind: source.type,
        quickAdd: true,
        initialCategoryId: source.categorySyncIdOverride == null
            ? source.categoryId
            : syntheticIdForSyncId(source.categorySyncIdOverride!),
        initialAccountId: source.accountSyncIdOverride == null
            ? source.accountId
            : syntheticIdForSyncId(source.accountSyncIdOverride!),
        initialToAccountId: source.toAccountSyncIdOverride == null
            ? source.toAccountId
            : syntheticIdForSyncId(source.toAccountSyncIdOverride!),
        initialAmount: source.amount,
        initialDate: now ?? DateTime.now(),
        initialNote: source.note,
        initialTagIds: List.unmodifiable(tagIds),
        initialExcludeFromStats: source.excludeFromStats,
        initialExcludeFromBudget: source.excludeFromBudget,
        initialCurrencyCode: source.currencyCode,
        initialNativeAmount: source.nativeAmount,
      );

  @override
  ConsumerState<TransactionEditorPage> createState() =>
      _TransactionEditorPageState();
}

class _TransactionEditorPageState extends ConsumerState<TransactionEditorPage> {
  late int _selectedType;
  Category? _cardCategory;
  // 按分类记忆账户:当前分类的使用统计候选(chip 排序)+ 智能默认
  List<int> _cardUsageOrder = const [];
  GlobalKey<AmountEditorSheetState> _cardEditorKey =
      GlobalKey<AmountEditorSheetState>();
  final _transferEditorKey = GlobalKey<TransferFormState>();
  final _moreCategoriesFallback = ValueNotifier<VoidCallback?>(null);
  bool _cardReset = false;
  int? _retryTransactionId;
  bool _cardDirty = false;
  bool _cardReady = false;
  bool _cardInitFailed = false;
  bool _cardSaving = false;
  bool _homeScrollScheduled = false;
  int? _cardInitialAccountId;
  late int _cardLedgerId;
  late DateTime _cardInitialDate;

  @override
  void dispose() {
    _moreCategoriesFallback.dispose();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _cardInitialDate = widget.initialDate ?? DateTime.now();
    _selectedType = widget.initialKind == 'income'
        ? 1
        : widget.initialKind == 'transfer'
            ? 2
            : 0;
    _cardLedgerId = ref.read(currentLedgerIdProvider);
    _initializeCardEditor();
  }

  Future<void> _initializeCardEditor() async {
    if (_cardInitFailed) setState(() => _cardInitFailed = false);
    try {
      final repo = ref.read(repositoryProvider);
      final initialId = widget.initialCategoryId;
      Category? category;
      if (initialId != null) {
        category = initialId < 0 && repo is LocalRepository
            ? await repo.db.findCategoryBySyntheticId(initialId)
            : await repo.getCategoryById(initialId);
      }
      final account = widget.initialAccountId ??
          (widget.editingTransactionId == null && !widget.isCopy
              ? await defaultRecordingAccount(
                  ref, widget.initialKind, _cardLedgerId)
              : null);
      if (!mounted) return;
      setState(() {
        _cardCategory = category;
        _cardInitialAccountId = account;
        _cardReady = true;
      });
      // 深链带分类无账户时,统计优先于全局默认(上面已应用全局默认)
      if (category != null) {
        await _applyCardSmartDefault(category, widget.initialKind);
      }
    } catch (_) {
      if (mounted) setState(() => _cardInitFailed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cards = BeeCardTheme.fromBrightness(theme.brightness);
    final l10n = AppLocalizations.of(context);
    final onPrimary =
        ThemeData.estimateBrightnessForColor(theme.colorScheme.primary) ==
                Brightness.light
            ? const Color(0xff262829)
            : Colors.white;
    final kind = _selectedType == 1
        ? 'income'
        : _selectedType == 2
            ? 'transfer'
            : 'expense';
    final preferredColumns = kind == 'transfer'
        ? 4
        : ref.watch(recordingCategoryColumnsProvider
            .select((preference) => preference.valueOrNull ?? 4));
    return Theme(
      data: theme.copyWith(
          textButtonTheme: TextButtonThemeData(
              style: TextButton.styleFrom(
                  foregroundColor: theme.colorScheme.onSurfaceVariant)),
          filledButtonTheme: FilledButtonThemeData(
              style: FilledButton.styleFrom(
                  foregroundColor: onPrimary,
                  backgroundColor: theme.colorScheme.primary,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16)))),
          outlinedButtonTheme: OutlinedButtonThemeData(
              style: OutlinedButton.styleFrom(
                  foregroundColor: theme.colorScheme.onSurface,
                  shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(16)))),
          colorScheme: theme.colorScheme.copyWith(onPrimary: onPrimary),
          extensions: [
            ...theme.extensions.values
                .where((extension) => extension is! BeeCardTheme),
            cards
          ]),
      child: V4PageScaffold(
          backgroundColor: cards.canvas,
          body: SafeArea(
              child: AbsorbPointer(
            absorbing: _cardSaving,
            child: Column(children: [
              RecordingHeader(
                  height: MediaQuery.sizeOf(context).height -
                              MediaQuery.viewPaddingOf(context).vertical <
                          720
                      ? (MediaQuery.sizeOf(context).width <= 340 ? 44 : 46)
                      : 50,
                  labels: [
                    l10n.categoryExpense,
                    l10n.categoryIncome,
                    l10n.transferTitle
                  ],
                  selectedIndex: _selectedType,
                  backLabel: l10n.commonBack,
                  onBack: () => Navigator.maybePop(context),
                  moreLabel: l10n.txFlagMoreOptions,
                  onMore: kind == 'transfer'
                      ? null
                      : () =>
                          _cardEditorKey.currentState?.showRecordingOptions(),
                  onChanged: _changeType),
              if (widget.topBanner != null) widget.topBanner!,
              Expanded(
                child: _cardInitFailed
                    ? Center(
                        child: TextButton(
                            onPressed: _initializeCardEditor,
                            child: Text(l10n.v4RecordingRetry)))
                    : !_cardReady
                        ? const Center(child: CircularProgressIndicator())
                        : kind == 'transfer'
                            ? TransferForm(
                                key: _transferEditorKey,
                                systemKeyboardVisible:
                                    MediaQuery.viewInsetsOf(context).bottom >
                                        kMinInteractiveDimension,
                                onSavingChanged: (saving) {
                                  if (mounted) {
                                    setState(() => _cardSaving = saving);
                                  }
                                },
                                onTransferComplete: () {
                                  _showLatestAfterRecording();
                                  Navigator.pop(context);
                                },
                                onTransferSaved: widget.onTransactionSaved == null
                                    ? null
                                    : (txId, amount, fromAccountId, note,
                                            ledgerId) =>
                                        widget.onTransactionSaved!(
                                          txId,
                                          kind: 'transfer',
                                          amount: amount,
                                          categoryName: l10n.transferTitle,
                                          accountId: fromAccountId,
                                          note: note,
                                          ledgerId: ledgerId,
                                        ),
                                initialFromAccountId: widget.initialAccountId,
                                initialToAccountId: widget.initialToAccountId,
                                editingTransactionId:
                                    widget.editingTransactionId,
                                initialAmount: widget.initialAmount,
                                initialNote: widget.initialNote,
                                initialDate: widget.initialDate,
                                initialTagIds: widget.initialTagIds,
                                initialPendingAttachments:
                                    widget.initialAttachments,
                                initialExcludeFromStats:
                                    widget.initialExcludeFromStats,
                                initialExcludeFromBudget:
                                    widget.initialExcludeFromBudget,
                                initialCurrencyCode: widget.initialCurrencyCode,
                                initialNativeAmount: widget.initialNativeAmount,
                              )
                            : AmountEditorSheet(
                                key: _cardEditorKey,
                                cardLayout: true,
                                systemKeyboardVisible:
                                    // Some floating/minimized IMEs report a
                                    // 1px inset without covering the editor.
                                    MediaQuery.viewInsetsOf(context).bottom >
                                        kMinInteractiveDimension,
                                categoryName: _cardCategory?.name ?? '',
                                categoryId: _cardCategory?.id,
                                categorySyncId: (_cardCategory?.id ?? 0) < 0
                                    ? _cardCategory?.syncId
                                    : null,
                                categorySection: RecordingCategorySection(
                                    ledgerId: _cardLedgerId,
                                    kind: kind,
                                    preferredColumns: preferredColumns,
                                    selectedId: _cardCategory?.id,
                                    moreInDetails: _moreCategoriesFallback,
                                    onSelected: (category) =>
                                        _onCardCategorySelected(category, kind)),
                                moreCategoriesFallback: _moreCategoriesFallback,
                                canSubmit: _cardCategory != null,
                                onLedgerChanged:
                                    widget.editingTransactionId == null &&
                                            !widget.isCopy
                                        ? _changeCardLedger
                                        : null,
                                externalDraftChanged: _cardDirty,
                                initialDate: _cardInitialDate,
                                initialAmount:
                                    _cardReset ? null : widget.initialAmount,
                                initialNote:
                                    _cardReset ? null : widget.initialNote,
                                initialAccountId: _cardInitialAccountId,
                                initialTagIds:
                                    _cardReset ? null : widget.initialTagIds,
                                initialPendingAttachments: _cardReset
                                    ? null
                                    : widget.initialAttachments,
                                showAccountPicker: true,
                                usageOrderAccountIds: _cardUsageOrder,
                                ledgerId: _cardLedgerId,
                                editingTransactionId:
                                    widget.editingTransactionId,
                                transactionKind: kind,
                                initialExcludeFromStats:
                                    widget.initialExcludeFromStats,
                                initialExcludeFromBudget:
                                    widget.initialExcludeFromBudget,
                                initialCurrencyCode: _cardReset
                                    ? null
                                    : widget.initialCurrencyCode,
                                initialNativeAmount: _cardReset
                                    ? null
                                    : widget.initialNativeAmount,
                                allowContinueAdding: !widget.isCopy &&
                                    widget.editingTransactionId == null &&
                                    widget.onTransactionSaved == null,
                                onSubmit: (result) async {
                                  final category = _cardCategory;
                                  if (category == null || _cardSaving) return;
                                  setState(() => _cardSaving = true);
                                  try {
                                    await _saveTransaction(
                                        category, kind, result,
                                        targetLedgerId: _cardLedgerId);
                                  } finally {
                                    if (mounted) {
                                      setState(() => _cardSaving = false);
                                    }
                                  }
                                }),
              ),
            ]),
          ))),
    );
  }

  Future<void> _changeCardLedger(int ledgerId) async {
    final kind = _selectedType == 1 ? 'income' : 'expense';
    final accountId = await defaultRecordingAccount(ref, kind, ledgerId);
    if (!mounted) return;
    ref.read(currentLedgerIdProvider.notifier).state = ledgerId;
    _moreCategoriesFallback.value = null;
    setState(() {
      _cardLedgerId = ledgerId;
      _cardInitialAccountId = accountId;
      _cardCategory = null;
      _cardUsageOrder = const [];
      _cardDirty = false;
      _cardReset = true;
      _cardInitialDate = DateTime.now();
      _retryTransactionId = null;
      _cardEditorKey = GlobalKey<AmountEditorSheetState>();
    });
  }

  Future<void> _changeType(int index) async {
    if (!_cardReady || _cardSaving || _selectedType == index) return;
    final previousIndex = _selectedType;
    final previousLedger = _cardLedgerId;
    final crossesTransfer = index == 2 || previousIndex == 2;
    final hasInput = previousIndex == 2
        ? (_transferEditorKey.currentState?.hasContentToDiscard ?? false)
        : _cardCategory != null ||
            (_cardEditorKey.currentState?.hasContentToDiscard ?? false);
    if (crossesTransfer && hasInput) {
      final l10n = AppLocalizations.of(context);
      final discard = await showBeeConfirm(context,
          title: l10n.v4RecordingDiscardTitle,
          message: l10n.v4RecordingDiscardMessage,
          confirmLabel: l10n.commonConfirm,
          cancelLabel: l10n.commonCancel);
      if (!discard || !mounted) return;
    }
    var hadChanges = _cardCategory != null ||
        (_cardEditorKey.currentState?.hasDraftChanges ?? false);
    if (!hadChanges &&
        previousIndex != 2 &&
        index != 2 &&
        widget.editingTransactionId == null &&
        !widget.isCopy &&
        widget.initialAccountId == null &&
        widget.initialCurrencyCode == null) {
      final accountId = await defaultRecordingAccount(
          ref, index == 1 ? 'income' : 'expense', _cardLedgerId);
      if (!mounted ||
          _selectedType != previousIndex ||
          _cardLedgerId != previousLedger) {
        return;
      }
      // Input may have changed while the default account was loading.
      hadChanges = _cardCategory != null ||
          (_cardEditorKey.currentState?.hasDraftChanges ?? false);
      if (!hadChanges &&
          (_cardEditorKey.currentState
                  ?.applyDefaultAccountIfUntouched(accountId) ??
              false)) {
        _cardInitialAccountId = accountId;
      }
    }
    if (!mounted ||
        _selectedType != previousIndex ||
        _cardLedgerId != previousLedger) {
      return;
    }
    _moreCategoriesFallback.value = null;
    setState(() {
      _selectedType = index;
      _cardCategory = null;
      _cardUsageOrder = const [];
      _cardDirty = crossesTransfer ? false : hadChanges;
    });
  }

  /// 按分类记忆账户:选分类后按该分类使用统计预填常用账户,无统计回退全局
  /// 默认;账户 chip 按 usage 顺序排列。等待期分类/账本已切换时丢弃结果。
  Future<void> _onCardCategorySelected(Category category, String kind) async {
    setState(() {
      _cardCategory = category;
      _cardDirty = true;
    });
    await _applyCardSmartDefault(category, kind);
  }

  Future<void> _applyCardSmartDefault(Category? category, String kind) async {
    if (category == null) return;
    // 编辑/复制保持原值;调用方显式指定账户时不覆盖
    if (widget.editingTransactionId != null || widget.isCopy) return;
    if (widget.initialAccountId != null) return;
    final ledgerId = _cardLedgerId;
    // P2-3:手选外币时按同币种过滤候选与兜底,避免智能默认把币种拉回本位币
    final pickedCurrency = _cardEditorKey.currentState?.pickedCurrencyCode;
    final results = await Future.wait<Object?>([
      categoryAccountOrderByIds(
        ref: ref,
        ledgerId: ledgerId,
        categoryId: category.id >= 0 ? category.id : null,
        categorySyncId: category.id < 0 ? category.syncId : null,
        currencyWanted: pickedCurrency,
      ),
      defaultAccountForKind(ref, kind, ledgerId,
          currencyWanted: pickedCurrency),
    ]);
    if (!mounted ||
        _cardCategory?.id != category.id ||
        _cardLedgerId != ledgerId) {
      return;
    }
    final order = results[0] as List<int>;
    final fallback = results[1] as int?;
    // P2-2:无论是否有候选,都先同步为新分类的顺序,清掉旧分类的陈旧排序
    setState(() => _cardUsageOrder = order);
    var smart = order.isNotEmpty ? order.first : fallback;
    // P1-1 fallback 门禁:共享账本 Editor 视角下选择器只列 mirror synthetic
    // 账户,正 id 全局默认不可见;静默写入会错位归属(P1-1 旁路)。
    if (order.isEmpty && fallback != null) {
      final editorInShared = await isEditorInSharedLedger(ref, ledgerId);
      if (!mounted || _cardCategory?.id != category.id) return;
      if (editorInShared) smart = null;
    }
    if (smart == null) return;
    // P0:选分类本身即用户意图,走专用入口,不被金额草稿/置脏守卫拒绁;
    // P1a:应用成功后同步基线,避免深链零输入编辑器误弹「放弃编辑」。
    final applied = _cardEditorKey.currentState
        ?.applyCategoryDefaultAccount(smart);
    if (applied == true && smart != _cardInitialAccountId) {
      setState(() => _cardInitialAccountId = smart);
    }
  }

  void _showLatestAfterRecording() {
    if (widget.editingTransactionId != null || _homeScrollScheduled) return;
    final route = ModalRoute.of(context);
    if (route == null) return;
    _homeScrollScheduled = true;
    final homeScroll = ref.read(homeScrollToTopProvider.notifier);
    // Wait for the editor to exit, including after a series of saves.
    unawaited(route.completed.then((_) {
      if (homeScroll.mounted) homeScroll.state++;
    }));
  }

  Future<void> _saveTransaction(
    Category c,
    String kind,
    AmountEditorResult res, {
    required int targetLedgerId,
  }) async {
    int? createdTxId;
    await persistRecordingDraft(ref,
        ledgerId: targetLedgerId,
        category: c,
        kind: kind,
        result: res,
        editingId: widget.editingTransactionId ?? _retryTransactionId,
        onCreated: (id) {
          _retryTransactionId = id;
          createdTxId = id;
        });
    final savedTxId =
        widget.editingTransactionId ?? createdTxId ?? _retryTransactionId;
    if (savedTxId != null && widget.onTransactionSaved != null) {
      await widget.onTransactionSaved!(
        savedTxId,
        kind: kind,
        amount: res.amount,
        categoryName: c.name,
        accountId: res.accountId,
        note: res.note,
        ledgerId: targetLedgerId,
      );
    }
    // 更新小组件数据（后台执行，不阻塞UI）
    if (mounted) {
      _showLatestAfterRecording();
      updateAppWidget(ref);
    }
    _retryTransactionId = null;
    if (res.continueAdding && mounted) {
      setState(() {
        _cardEditorKey = GlobalKey<AmountEditorSheetState>();
        _cardReset = true;
        _cardCategory = null;
        _cardUsageOrder = const []; // P2-2:重置后空白编辑器不残留旧分类排序
        _cardDirty = false;
        _retryTransactionId = null;
        _cardInitialDate = DateTime.now();
      });
    }
    if (!res.continueAdding && mounted && Navigator.of(context).canPop()) {
      Navigator.of(context).pop();
    }
    if (res.continueAdding && mounted) {
      showBeeToast(
        context,
        AppLocalizations.of(context).transactionSavedNextCategory,
        tone: BeeTone.success,
      );
    }
    // 反馈：轻微触感 + 系统点击音
    HapticFeedback.lightImpact();
    SystemSound.play(SystemSoundType.click);
  }
}
