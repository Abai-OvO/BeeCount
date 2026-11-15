import 'package:flutter_test/flutter_test.dart';
import 'package:drift/native.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:beecount/data/db.dart';
import 'package:beecount/data/repositories/local/local_repository.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late BeeDatabase db;
  late LocalRepository repo;
  late int a; // 初始 100
  late int b;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = BeeDatabase.forTesting(NativeDatabase.memory());
    repo = LocalRepository(db);
    await db.customStatement(
        "INSERT INTO ledgers(id,name,currency) VALUES(1,'日常生活','CNY')");
    a = await repo.createAccount(
        ledgerId: 1, name: '主卡', initialBalance: 100, type: 'bank_card');
    b = await repo.createAccount(ledgerId: 1, name: '现金', type: 'cash');
  });
  tearDown(() async => db.close());

  test('运行余额 = 初始 + 收入 − 支出 − 转出 + 转入,自转账净 0', () async {
    final tx1 = await repo.addTransaction(
        ledgerId: 1,
        type: 'income',
        amount: 30,
        accountId: a,
        happenedAt: DateTime(2026, 1, 1));
    final tx2 = await repo.addTransaction(
        ledgerId: 1,
        type: 'expense',
        amount: 12,
        accountId: a,
        happenedAt: DateTime(2026, 1, 2));
    final tx3 = await repo.addTransaction(
        ledgerId: 1,
        type: 'transfer',
        amount: 50,
        accountId: a,
        toAccountId: b,
        happenedAt: DateTime(2026, 1, 3));
    final tx4 = await repo.addTransaction(
        ledgerId: 1,
        type: 'income',
        amount: 20,
        accountId: b,
        happenedAt: DateTime(2026, 1, 4));
    // DB 层直插自转账(账户自己转给自己):getAccountBalance 口径下净 0
    final tx5 = await db.customInsert(
        "INSERT INTO transactions (ledger_id, type, amount, account_id, "
        "to_account_id, happened_at) VALUES (1,'transfer',10,$a,$a,"
        "${DateTime(2026, 1, 5).millisecondsSinceEpoch ~/ 1000})");

    final balances = await repo.getAccountRunningBalances(a);

    expect(balances[tx1], 130); // 100 + 30
    expect(balances[tx2], 118); // −12
    expect(balances[tx3], 68); // −50 转出
    expect(balances[tx4], isNull); // B 的收入不在 A 的范围里
    expect(balances[tx5], 68); // 自转账净 0,余额不变
    // 终点与 getAccountBalance 口径一致
    expect(balances[tx5], await repo.getAccountBalance(a));

    // B 视角:转入 +50,收入 +20
    final bBalances = await repo.getAccountRunningBalances(b);
    expect(bBalances[tx3], 50);
    expect(bBalances[tx4], 70);
  });

  test('同秒多笔按 id 稳定逐笔累计(ROWS 帧)', () async {
    final t1 = await repo.addTransaction(
        ledgerId: 1,
        type: 'income',
        amount: 10,
        accountId: a,
        happenedAt: DateTime(2026, 1, 1, 12));
    final t2 = await repo.addTransaction(
        ledgerId: 1,
        type: 'expense',
        amount: 5,
        accountId: a,
        happenedAt: DateTime(2026, 1, 1, 12)); // 同一秒
    final balances = await repo.getAccountRunningBalances(a);
    // 同秒内按 id 升序:先 +10 再 −5
    expect(balances[t1], 110);
    expect(balances[t2], 105);
  });

  test('无交易账户返回空,账户不存在返回空', () async {
    expect(await repo.getAccountRunningBalances(b), isEmpty);
    expect(await repo.getAccountRunningBalances(999), isEmpty);
  });
}
