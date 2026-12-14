import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../models/protocol.dart';
import '../../state/hub_providers.dart';
import '../screens/settings_nodes_screen.dart';
import '../theme/account_palette.dart';

/// Slim `44px` horizontal quick-switch micro-pill strip underneath the top bar.
///
/// Designed for effortless one-tap switching on tall Android screens (e.g. realme GT6),
/// paired with [showAccountMatrixBottomSheet] for thumb-zone full account browsing.
class AccountCapsuleBar extends StatelessWidget {
  const AccountCapsuleBar({
    super.key,
    required this.accounts,
    required this.activeAccountId,
    required this.onSelectAccount,
    this.onOpenMatrixSheet,
  });

  final List<AccountNodeSummary> accounts;
  final String? activeAccountId;
  final ValueChanged<String> onSelectAccount;
  final VoidCallback? onOpenMatrixSheet;

  @override
  Widget build(BuildContext context) {
    if (accounts.isEmpty) {
      return SizedBox(
        height: 44,
        child: Center(
          child: Text(
            '暂无独立账号，点击右上角设置快速添加',
            style: TextStyle(
              color: AccountPalette.secondaryText(context),
              fontSize: 12.5,
            ),
          ),
        ),
      );
    }

    final int totalItems =
        accounts.length + (onOpenMatrixSheet != null ? 1 : 0);

    return SizedBox(
      height: 44,
      child: ListView.separated(
        key: const ValueKey<String>('account_capsule_list'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 5),
        itemCount: totalItems,
        separatorBuilder: (BuildContext context, int index) =>
            const SizedBox(width: 8),
        itemBuilder: (BuildContext context, int index) {
          if (index == accounts.length && onOpenMatrixSheet != null) {
            return _AllAccountsPill(onTap: onOpenMatrixSheet!);
          }
          final AccountNodeSummary account = accounts[index];
          final bool selected = account.accountId == activeAccountId;
          return _AccountMicroPill(
            account: account,
            selected: selected,
            onTap: () {
              HapticFeedback.selectionClick();
              onSelectAccount(account.accountId);
            },
          );
        },
      ),
    );
  }
}

class _AccountMicroPill extends StatelessWidget {
  const _AccountMicroPill({
    required this.account,
    required this.selected,
    required this.onTap,
  });

  final AccountNodeSummary account;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color accent = AccountPalette.accentFor(account);
    final Color ledColor = AccountPalette.healthColor(account.healthState);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('capsule_${account.accountId}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? accent.withAlpha(isDark ? 56 : 26)
                : AccountPalette.softPillSurface(context),
            borderRadius: BorderRadius.circular(20),
            border: selected
                ? Border.all(
                    color: accent.withAlpha(isDark ? 190 : 125),
                    width: 1.2,
                  )
                : null,
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                width: 7,
                height: 7,
                decoration: BoxDecoration(
                  color: ledColor,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 7),
              Text(
                account.alias,
                style: TextStyle(
                  color: selected
                      ? accent
                      : AccountPalette.primaryText(context),
                  fontSize: 12.5,
                  fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
                ),
              ),
              if (account.requiresHumanTakeover) ...<Widget>[
                const SizedBox(width: 5),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 5,
                    vertical: 1,
                  ),
                  decoration: BoxDecoration(
                    color: const Color(0xFFF43F5E),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: const Text(
                    '!',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 9.5,
                      fontWeight: FontWeight.w800,
                    ),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _AllAccountsPill extends StatelessWidget {
  const _AllAccountsPill({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: const ValueKey<String>('open_account_matrix_pill'),
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        borderRadius: BorderRadius.circular(20),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: AccountPalette.softPillSurface(context),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                '全部',
                style: TextStyle(
                  color: AccountPalette.secondaryText(context),
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: 2),
              Icon(
                Icons.keyboard_arrow_down_rounded,
                size: 16,
                color: AccountPalette.secondaryText(context),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Telegram-inspired thumb-zone Material 3 Bottom Sheet for instant multi-account switching.
Future<void> showAccountMatrixBottomSheet(
  BuildContext context,
  WidgetRef ref, {
  VoidCallback? onOpenSettings,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    backgroundColor: Colors.transparent,
    builder: (BuildContext sheetContext) {
      return _AccountMatrixSheet(
        onOpenSettings: onOpenSettings ??
            () {
              Navigator.of(context).push(
                MaterialPageRoute<void>(
                  builder: (_) => const SettingsNodesScreen(),
                ),
              );
            },
      );
    },
  );
}

enum _AccountFilter { all, muse, gemini, remote }

class _AccountMatrixSheet extends ConsumerStatefulWidget {
  const _AccountMatrixSheet({required this.onOpenSettings});

  final VoidCallback onOpenSettings;

  @override
  ConsumerState<_AccountMatrixSheet> createState() =>
      _AccountMatrixSheetState();
}

class _AccountMatrixSheetState extends ConsumerState<_AccountMatrixSheet> {
  _AccountFilter _filter = _AccountFilter.all;

  List<AccountNodeSummary> _applyFilter(List<AccountNodeSummary> accounts) {
    switch (_filter) {
      case _AccountFilter.all:
        return accounts;
      case _AccountFilter.muse:
        return accounts
            .where((AccountNodeSummary a) => a.platform == PlatformType.muse)
            .toList();
      case _AccountFilter.gemini:
        return accounts
            .where((AccountNodeSummary a) => a.platform == PlatformType.gemini)
            .toList();
      case _AccountFilter.remote:
        return accounts
            .where(
              (AccountNodeSummary a) =>
                  a.platform == PlatformType.webApp ||
                  a.platform == PlatformType.androidApp,
            )
            .toList();
    }
  }

  @override
  Widget build(BuildContext context) {
    final HubState hub = ref.watch(hubControllerProvider);
    final List<AccountNodeSummary> filtered = _applyFilter(hub.accounts);
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color surface = AccountPalette.cardSurface(context);
    final Color primaryText = AccountPalette.primaryText(context);
    final Color secondaryText = AccountPalette.secondaryText(context);
    final double maxHeight = MediaQuery.of(context).size.height * 0.78;

    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: BoxDecoration(
        color: surface,
        borderRadius: const BorderRadius.vertical(top: Radius.circular(28)),
        border: isDark
            ? Border(
                top: BorderSide(
                  color: AccountPalette.subtleBorder(context),
                  width: 0.9,
                ),
              )
            : null,
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            const SizedBox(height: 10),
            Container(
              width: 38,
              height: 4,
              decoration: BoxDecoration(
                color: secondaryText.withAlpha(80),
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 16, 10),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          '切换账号',
                          style: TextStyle(
                            color: primaryText,
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '共 ${hub.accounts.length} 个独立线路账号 · 1:1 严格隔离',
                          style: TextStyle(color: secondaryText, fontSize: 12),
                        ),
                      ],
                    ),
                  ),
                  FilledButton.tonalIcon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      widget.onOpenSettings();
                    },
                    icon: const Icon(Icons.add_rounded, size: 18),
                    label: const Text('添加/配对', style: TextStyle(fontSize: 12.5)),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 8,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            SizedBox(
              height: 40,
              child: ListView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 16),
                children: <Widget>[
                  _FilterChipPill(
                    label: '全部 (${hub.accounts.length})',
                    selected: _filter == _AccountFilter.all,
                    onTap: () => setState(() => _filter = _AccountFilter.all),
                  ),
                  const SizedBox(width: 8),
                  _FilterChipPill(
                    label: 'Muse',
                    selected: _filter == _AccountFilter.muse,
                    onTap: () => setState(() => _filter = _AccountFilter.muse),
                  ),
                  const SizedBox(width: 8),
                  _FilterChipPill(
                    label: 'Gemini',
                    selected: _filter == _AccountFilter.gemini,
                    onTap: () =>
                        setState(() => _filter = _AccountFilter.gemini),
                  ),
                  const SizedBox(width: 8),
                  _FilterChipPill(
                    label: '网页与云安卓',
                    selected: _filter == _AccountFilter.remote,
                    onTap: () =>
                        setState(() => _filter = _AccountFilter.remote),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            Flexible(
              child: filtered.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.symmetric(vertical: 32),
                      child: Text(
                        '该分类下暂无账号',
                        style: TextStyle(color: secondaryText, fontSize: 13.5),
                      ),
                    )
                  : ListView.separated(
                      shrinkWrap: true,
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 20),
                      itemCount: filtered.length,
                      separatorBuilder: (BuildContext context, int index) =>
                          const SizedBox(height: 10),
                      itemBuilder: (BuildContext context, int index) {
                        final AccountNodeSummary account = filtered[index];
                        final bool isActive =
                            account.accountId == hub.activeAccountId;
                        return _AccountMatrixCard(
                          account: account,
                          isActive: isActive,
                          onTap: () {
                            HapticFeedback.selectionClick();
                            Navigator.of(context).pop();
                            ref
                                .read(hubControllerProvider.notifier)
                                .selectAccount(account.accountId);
                          },
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class _FilterChipPill extends StatelessWidget {
  const _FilterChipPill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final Color primary = Theme.of(context).colorScheme.primary;
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: () {
          HapticFeedback.selectionClick();
          onTap();
        },
        borderRadius: BorderRadius.circular(18),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: selected
                ? primary.withAlpha(isDark ? 65 : 28)
                : AccountPalette.softPillSurface(context),
            borderRadius: BorderRadius.circular(18),
          ),
          child: Text(
            label,
            style: TextStyle(
              color: selected ? primary : AccountPalette.secondaryText(context),
              fontSize: 12.5,
              fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            ),
          ),
        ),
      ),
    );
  }
}

class _AccountMatrixCard extends StatelessWidget {
  const _AccountMatrixCard({
    required this.account,
    required this.isActive,
    required this.onTap,
  });

  final AccountNodeSummary account;
  final bool isActive;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final bool isDark = Theme.of(context).brightness == Brightness.dark;
    final Color accent = AccountPalette.accentFor(account);
    final Color healthColor = AccountPalette.healthColor(account.healthState);
    final String healthLabel = AccountPalette.friendlyHealthLabel(
      account.healthState,
      account.online,
    );
    final String flag = AccountPalette.regionFlag(account.region);
    final String ipTail = AccountPalette.ipTail(account.egressIpMasked);
    final String regionText =
        account.region.isEmpty ? '独立节点' : account.region;
    final String latencyText =
        account.online ? '${account.latencyMs}ms' : '离线';

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(20),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 160),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
          decoration: BoxDecoration(
            color: isActive
                ? accent.withAlpha(isDark ? 42 : 20)
                : AccountPalette.softPillSurface(context),
            borderRadius: BorderRadius.circular(20),
            border: isActive
                ? Border.all(
                    color: accent.withAlpha(isDark ? 190 : 120),
                    width: 1.3,
                  )
                : null,
          ),
          child: Row(
            children: <Widget>[
              Stack(
                clipBehavior: Clip.none,
                children: <Widget>[
                  Container(
                    width: 44,
                    height: 44,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: accent,
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Text(
                      AccountPalette.platformShortLetter(account.platform),
                      style: const TextStyle(
                        color: Colors.white,
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  Positioned(
                    right: -2,
                    bottom: -2,
                    child: Container(
                      width: 13,
                      height: 13,
                      decoration: BoxDecoration(
                        color: healthColor,
                        shape: BoxShape.circle,
                        border: Border.all(
                          color: AccountPalette.cardSurface(context),
                          width: 2,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            account.alias,
                            style: TextStyle(
                              color: AccountPalette.primaryText(context),
                              fontSize: 15,
                              fontWeight: FontWeight.w700,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: accent.withAlpha(isDark ? 55 : 26),
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            AccountPalette.platformShortBadge(account.platform),
                            style: TextStyle(
                              color: accent,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      '$flag $regionText $ipTail · $latencyText',
                      style: TextStyle(
                        color: AccountPalette.secondaryText(context),
                        fontSize: 12,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                decoration: BoxDecoration(
                  color: healthColor.withAlpha(isDark ? 48 : 26),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Text(
                  healthLabel,
                  style: TextStyle(
                    color: healthColor,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              if (isActive) ...<Widget>[
                const SizedBox(width: 8),
                Icon(Icons.check_circle_rounded, color: accent, size: 20),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
