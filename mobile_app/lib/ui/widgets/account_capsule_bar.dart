import 'package:flutter/material.dart';

import '../../models/protocol.dart';
import '../theme/account_palette.dart';

/// Top persistent horizontal account switcher bar (`<30ms` instant cabin swap).
///
/// Each capsule renders:
/// `[Platform] Alias · Region .IP · ms · Health LED`
class AccountCapsuleBar extends StatelessWidget {
  const AccountCapsuleBar({
    super.key,
    required this.accounts,
    required this.activeAccountId,
    required this.onSelectAccount,
  });

  final List<AccountNodeSummary> accounts;
  final String? activeAccountId;
  final ValueChanged<String> onSelectAccount;

  @override
  Widget build(BuildContext context) {
    if (accounts.isEmpty) {
      return const SizedBox(
        height: 60,
        child: Center(
          child: Text(
            '暂无 1:1 绑定账号，请在右上角设置中新增节点',
            style: TextStyle(color: Color(0xFF94A3B8), fontSize: 13),
          ),
        ),
      );
    }

    return SizedBox(
      height: 66,
      child: ListView.separated(
        key: const ValueKey<String>('account_capsule_list'),
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        itemCount: accounts.length,
        separatorBuilder: (BuildContext context, int index) =>
            const SizedBox(width: 10),
        itemBuilder: (BuildContext context, int index) {
          final AccountNodeSummary account = accounts[index];
          final bool selected = account.accountId == activeAccountId;
          return _AccountCapsule(
            account: account,
            selected: selected,
            onTap: () => onSelectAccount(account.accountId),
          );
        },
      ),
    );
  }
}

class _AccountCapsule extends StatelessWidget {
  const _AccountCapsule({
    required this.account,
    required this.selected,
    required this.onTap,
  });

  final AccountNodeSummary account;
  final bool selected;
  final VoidCallback onTap;

  String _ipTail(String masked) {
    final String cleaned = masked.trim();
    if (cleaned.isEmpty) return '.--';
    final List<String> parts = cleaned.split('.');
    if (parts.isEmpty) return cleaned;
    return '.${parts.last}';
  }

  @override
  Widget build(BuildContext context) {
    final Color accent = AccountPalette.accentFor(account);
    final Color ledColor = AccountPalette.healthColor(account.healthState);
    final String flag = AccountPalette.regionFlag(account.region);
    final String badge = AccountPalette.platformShortBadge(account.platform);
    final String ipTail = _ipTail(account.egressIpMasked);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        key: ValueKey<String>('capsule_${account.accountId}'),
        onTap: onTap,
        borderRadius: BorderRadius.circular(26),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 140),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: BoxDecoration(
            color: selected
                ? accent.withAlpha(42)
                : const Color(0xFF1E293B).withAlpha(215),
            borderRadius: BorderRadius.circular(26),
            border: Border.all(
              color: selected ? accent : const Color(0xFF334155),
              width: selected ? 1.8 : 1.0,
            ),
            boxShadow: selected
                ? <BoxShadow>[
                    BoxShadow(
                      color: accent.withAlpha(65),
                      blurRadius: 10,
                      offset: const Offset(0, 2),
                    ),
                  ]
                : const <BoxShadow>[],
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  color: accent.withAlpha(60),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[
                    Icon(
                      AccountPalette.platformIcon(account.platform),
                      size: 13,
                      color: accent,
                    ),
                    const SizedBox(width: 3),
                    Text(
                      badge,
                      style: TextStyle(
                        color: accent,
                        fontSize: 10,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    mainAxisSize: MainAxisSize.min,
                    children: <Widget>[
                      Text(
                        account.alias,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Container(
                        width: 8,
                        height: 8,
                        decoration: BoxDecoration(
                          color: ledColor,
                          shape: BoxShape.circle,
                          boxShadow: <BoxShadow>[
                            BoxShadow(
                              color: ledColor.withAlpha(150),
                              blurRadius: 5,
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 1),
                  Text(
                    '$flag ${account.region.isEmpty ? "VPS" : account.region} $ipTail · ${account.online ? "${account.latencyMs}ms" : "离线"}',
                    style: const TextStyle(
                      color: Color(0xFF94A3B8),
                      fontSize: 10.5,
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
