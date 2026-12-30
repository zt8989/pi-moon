// R8 评审探针（只在 /tmp 副本，仓库无此文件）：R7-m4 / obs-3 的 web_sse_tick
// 时序。每个用例在 emit 回调里模拟「写 socket 期间泵继续 web_push」。
fn r8_shared() -> WebShared {
  {
    abort: @ref.Ref(false),
    switching: @ref.Ref(false),
    events: @ref.Ref([]),
    base: @ref.Ref(0),
    dirty: @ref.Ref(false),
    dirty_gen: @ref.Ref(0),
    writer: @ref.Ref(None),
    pending: @ref.Ref(None),
    persist_lock: @async.Mutex(),
  }
}

fn r8_emit_into(sink : Array[String]) -> async (String) -> Unit {
  async fn(line) { sink.push(line) }
}

///| 基线：resync 分支，emit 期间没有任何 push —— 与编码方 obs-3 用例同形。
async test "R8-O3-0 resync 期间无 push：snapshot + cursor 跳队尾" {
  let shared = r8_shared()
  for index in 0..<1700 {
    web_push(shared, "evt-" + index.to_string())
  }
  let cursor : @ref.Ref[Int] = @ref.Ref(1)
  let written : Array[String] = []
  let wrote = web_sse_tick(
    shared,
    cursor,
    r8_emit_into(written),
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote)
  assert_eq(written.length(), 1)
  assert_eq(cursor.val, 1700)
  web_push(shared, "fresh-1")
  let after : Array[String] = []
  let wrote2 = web_sse_tick(
    shared,
    cursor,
    r8_emit_into(after),
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote2)
  assert_eq(after.length(), 1)
  assert_true(after[0].contains("fresh-1"))
}

///| R8 疑点：resync 的 snapshot() 在 emit **之前**求值；emit（写 socket）期间
/// 泵**原地追加**了 3 条事件（无砍半）。这 3 条不在快照里，下一帧必须送达。
/// 当前代码在 emit 之后读 events.length() 回写 cursor → 这 3 条被跳过。
async test "R8-O3-A resync emit 期间原地追加：下一帧必须送达快照之后的事件" {
  let shared = r8_shared()
  for index in 0..<1700 {
    web_push(shared, "evt-" + index.to_string())
  }
  // 窗口 899 条（evt-801..evt-1699），base=801
  assert_eq(shared.base.val, 801)
  assert_eq(shared.events.val.length(), 899)
  let cursor : @ref.Ref[Int] = @ref.Ref(1)
  let written : Array[String] = []
  let pushed : @ref.Ref[Int] = @ref.Ref(0)
  let snapshot_len_at_t0 : @ref.Ref[Int] = @ref.Ref(-1)
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
      // 模拟写 socket 的 yield 期间泵推了 3 条（原地追加，不触发砍半）
      for index in 0..<3 {
        web_push(shared, "during-" + index.to_string())
        pushed.val = pushed.val + 1
      }
    },
    fn() {
      snapshot_len_at_t0.val = shared.events.val.length()
      "{\"t\":\"snapshot\"}"
    },
  )
  assert_true(wrote)
  assert_eq(written.length(), 1)
  assert_eq(snapshot_len_at_t0.val, 899)
  assert_eq(pushed.val, 3)
  // 正确值：快照时刻的队尾 = base(801) + 899 = 1700（during-* 不在快照里）
  assert_eq(cursor.val, 1700)
  let after : Array[String] = []
  let _ = web_sse_tick(shared, cursor, r8_emit_into(after), fn() {
    "{\"t\":\"snapshot\"}"
  })
  // 用户可见后果：下一帧必须送达 during-0..2（它们发生在快照之后，不在快照里）
  assert_eq(after.length(), 3)
  assert_eq(cursor.val, 1703)
}

///| R8 疑点的砍半变体：resync emit 期间泵推了 800 条 → 旧数组原地长到
/// 1601 时砍半（drop=801，base 801→1602，旧数组冻结 1601），其余 98 条进
/// 新数组 → 新窗口 898 条 = evt-1602..1699（98，快照前）+ during-0..799
/// （800，快照后、全部存活）。
async test "R8-O3-B resync emit 期间砍半：cursor 不得超过快照时刻队尾" {
  let shared = r8_shared()
  for index in 0..<1700 {
    web_push(shared, "evt-" + index.to_string())
  }
  let cursor : @ref.Ref[Int] = @ref.Ref(1)
  let written : Array[String] = []
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
      for index in 0..<800 {
        web_push(shared, "during-" + index.to_string())
      }
    },
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote)
  assert_eq(written.length(), 1)
  assert_eq(shared.base.val, 1602)
  assert_eq(shared.events.val.length(), 898)
  // 快照时刻：base 801、长度 899 → 正确 cursor = 1700（= during-0 的绝对序号）
  assert_eq(cursor.val, 1700)
  let after : Array[String] = []
  let _ = web_sse_tick(shared, cursor, r8_emit_into(after), fn() {
    "{\"t\":\"snapshot\"}"
  })
  // 用户可见后果：下一帧必须从 during-0 续传到 during-799（800 条全在快照之后）
  assert_eq(after.length(), 800)
  assert_true(after[0].contains("during-0"))
  assert_eq(cursor.val, 1602 + 898)
  assert_true(after[after.length() - 1].contains("during-799"))
}

///| R7-m4 独立复现 1：写循环**中途**（第 2 条 emit 时）砍半，且砍半后继续
/// 追加进新数组。cursor 必须等于「最后一条已写事件的绝对序号 + 1」。
async test "R8-m4-1 写循环中途砍半 + 新数组继续追加：cursor 不过推进" {
  let shared = r8_shared()
  for index in 0..<10 {
    web_push(shared, "evt-" + index.to_string())
  }
  // 消费到 3（0..2 已收）；本帧应写 evt-3..evt-9 共 7 条
  let cursor : @ref.Ref[Int] = @ref.Ref(3)
  let written : Array[String] = []
  let halved = @ref.Ref(false)
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
      if written.length() == 2 && !halved.val {
        halved.val = true
        // 写循环进行中：泵 push 1700 条 → 旧数组到 1601 时砍半（drop=801，
        // base 0→801，旧数组冻结在 1601 = evt 10 + late-0..1590），其余
        // 109 条进新数组
        for index in 0..<1700 {
          web_push(shared, "late-" + index.to_string())
        }
      }
    },
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote)
  assert_eq(shared.base.val, 801)
  // 本帧从 evt-3 写到 late-1590
  assert_eq(written.length(), 1601 - 3)
  assert_true(written[0].contains("evt-3"))
  assert_true(written[written.length() - 1].contains("late-1590"))
  // 正确 cursor = 快照 base(0) + 冻结长度(1601) = 1601
  assert_eq(cursor.val, 1601)
  let resumed : Array[String] = []
  let wrote2 = web_sse_tick(
    shared,
    cursor,
    r8_emit_into(resumed),
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote2)
  // 新数组：late-791..1590（800）+ late-1591..1699（109）= 909；
  // start = 1601 - 801 = 800 → 恰好从 late-1591 续传 109 条
  assert_eq(resumed.length(), 109)
  assert_true(resumed[0].contains("late-1591"))
  assert_true(resumed[resumed.length() - 1].contains("late-1699"))
  assert_eq(cursor.val, 801 + 909)
}

///| R7-m4 独立复现 2：写循环期间**先原地追加**（数组变长，循环边界随之
/// 变长）**再砍半**——两种变异叠加。本帧把追加进旧数组的全部送达，cursor
/// = 快照 base + 冻结长度；下一帧从新窗口续传，不漏不重。
async test "R8-m4-2 写循环期间原地追加后再砍半：不漏不重" {
  let shared = r8_shared()
  for index in 0..<6 {
    web_push(shared, "evt-" + index.to_string())
  }
  let cursor : @ref.Ref[Int] = @ref.Ref(0)
  let written : Array[String] = []
  let step = @ref.Ref(0)
  let wrote = web_sse_tick(
    shared,
    cursor,
    async fn(line) {
      written.push(line)
      // 第 1 次写时追加 5 条（不砍半：6+5=11），第 2 次写时追加 1600 条
      // （旧数组原地长到 1601 时砍半：drop=801，base 0→801，旧数组冻结
      // 1601 = evt 6 + mid 5 + late-0..1589；late-1590..1599 进新数组）
      if step.val == 0 {
        step.val = 1
        for index in 0..<5 {
          web_push(shared, "mid-" + index.to_string())
        }
      } else if step.val == 1 {
        step.val = 2
        for index in 0..<1600 {
          web_push(shared, "late-" + index.to_string())
        }
      }
    },
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote)
  assert_eq(shared.base.val, 801)
  // 本帧送达旧数组全部 1601 条：evt-0..5、mid-0..4、late-0..1589
  assert_eq(written.length(), 1601)
  assert_true(written[written.length() - 1].contains("late-1589"))
  assert_eq(cursor.val, 1601)
  // 下一帧：新数组 = late-790..1589（800）+ late-1590..1599（10）= 810，
  // start = 1601 - 801 = 800 → 恰好从 late-1590 续传（不重不漏）
  web_push(shared, "fresh-1")
  let resumed : Array[String] = []
  let wrote2 = web_sse_tick(
    shared,
    cursor,
    r8_emit_into(resumed),
    fn() { "{\"t\":\"snapshot\"}" },
  )
  assert_true(wrote2)
  assert_eq(resumed.length(), 11)
  assert_true(resumed[0].contains("late-1590"))
  assert_true(resumed[10].contains("fresh-1"))
  assert_eq(cursor.val, 801 + 811)
}
