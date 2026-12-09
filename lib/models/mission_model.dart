enum MissionType { daily, weekly }

enum MissionCategory { steps, battle, streak, calories }

class MissionModel {
  final String missionId;
  final MissionType type;
  final String title;
  final String description;
  final MissionCategory category;
  final int targetValue;
  final int xpReward;
  final String difficulty; // "easy" | "medium" | "hard"

  /// When true, admin has asked us to feature this mission on the
  /// Home tab as a big card (alongside the active-battle card).
  /// Otherwise the mission lives only in the Missions tab.
  final bool shouldShowInHome;

  /// Optional admin-uploaded poster (PNG/JPG in the `mission-posters`
  /// Supabase Storage bucket). When set, the client shows a full-
  /// screen popup on next app open / foreground until the user
  /// dismisses it via the [X]. Dismissal is device-local and
  /// permanent per mission id.
  final String? posterUrl;

  /// Tiebreaker when multiple missions compete for the same slot
  /// (highest wins). Applies to both featured Home cards (ordering)
  /// and poster popups (only one poster per app open, highest wins).
  final int displayOrder;

  /// Optional instant the mission becomes live. `null` = live already.
  ///
  /// Distinct from [type], which people reliably confuse with this.
  /// [type] decides which `period_start` the progress row is keyed by,
  /// i.e. how often the counter RESETS (midnight vs Monday). This pair
  /// decides when the mission EXISTS. A `daily` mission with a
  /// three-day window resets its counter each midnight and retires
  /// after three days; both are true at once.
  final DateTime? startsAt;

  /// Optional instant the mission stops being live — **exclusive**, so
  /// this is the first moment it is no longer earnable. `null` = never
  /// expires. Half-open means two back-to-back windows can share a
  /// boundary without overlapping for a second.
  final DateTime? endsAt;

  const MissionModel({
    required this.missionId,
    required this.type,
    required this.title,
    required this.description,
    required this.category,
    required this.targetValue,
    required this.xpReward,
    required this.difficulty,
    this.shouldShowInHome = false,
    this.posterUrl,
    this.displayOrder = 100,
    this.startsAt,
    this.endsAt,
  });

  /// Build a MissionModel from a Supabase `public.missions` row. Note that
  /// the catalog table uses the missionId as the primary key (`id` column),
  /// not a generated uuid — matches the Firestore docId convention.
  factory MissionModel.fromSupabaseRow(Map<String, dynamic> d) {
    return MissionModel(
      missionId: d['id'] as String? ?? '',
      type: d['type'] == 'weekly' ? MissionType.weekly : MissionType.daily,
      title: d['title'] as String? ?? '',
      description: d['description'] as String? ?? '',
      category: _parseCategory(d['category'] as String? ?? 'steps'),
      targetValue: (d['target_value'] as num?)?.toInt() ?? 0,
      xpReward: (d['xp_reward'] as num?)?.toInt() ?? 0,
      difficulty: d['difficulty'] as String? ?? 'easy',
      shouldShowInHome: d['should_show_in_home'] as bool? ?? false,
      posterUrl: (d['poster_url'] as String?)?.trim().isEmpty ?? true
          ? null
          : d['poster_url'] as String?,
      displayOrder: (d['display_order'] as num?)?.toInt() ?? 100,
      startsAt: _parseTs(d['starts_at']),
      endsAt: _parseTs(d['ends_at']),
    );
  }

  /// Lenient timestamp parse. Returns null for null, empty, or garbage
  /// rather than throwing — a malformed `starts_at` degrades the
  /// mission to "always live", which is the pre-0068 behaviour and the
  /// only safe direction to fail in. A row cached by a build older
  /// than 0068 simply has no key here, which lands in the same place.
  static DateTime? _parseTs(Object? v) {
    if (v == null) return null;
    if (v is DateTime) return v.toLocal();
    final s = v.toString().trim();
    if (s.isEmpty) return null;
    return DateTime.tryParse(s)?.toLocal();
  }

  /// Whether the mission is inside its scheduling window at [now].
  ///
  /// `(null, null)` → always true, which is why migration 0068 is
  /// regression-free: every pre-existing row has both columns null.
  ///
  /// Gates four things — the Home featured deck, the poster popup, the
  /// `missionStats` denominator, and `StepService`'s XP award loop. The
  /// last one is the reason this isn't just a display concern: an ended
  /// mission left in that loop re-fires its false->true completion
  /// transition every midnight (because `period_start` rolls over) and
  /// pays its XP again, forever.
  bool isLiveAt(DateTime now) {
    final s = startsAt;
    final e = endsAt;
    if (s != null && now.isBefore(s)) return false;
    if (e != null && !now.isBefore(e)) return false;
    return true;
  }

  /// True once the mission has a known end that is still in the future
  /// — i.e. there is something worth counting down to.
  bool hasFutureEnd(DateTime now) {
    final e = endsAt;
    return e != null && now.isBefore(e);
  }

  /// How long until [endsAt], or null when the mission never expires.
  /// Clamped at zero so a just-expired mission reads "0s" rather than
  /// a negative duration.
  Duration? remainingAt(DateTime now) {
    final e = endsAt;
    if (e == null) return null;
    final d = e.difference(now);
    return d.isNegative ? Duration.zero : d;
  }
  static MissionCategory _parseCategory(String s) => switch (s) {
        'battle' => MissionCategory.battle,
        'streak' => MissionCategory.streak,
        'calories' => MissionCategory.calories,
        _ => MissionCategory.steps,
      };

  /// Client-side seed missions used when the admin-managed `missions`
  /// table hasn't yet supplied a catalog (fresh install, offline, or
  /// pre-launch). In v2 the entire catalog is admin-driven from the
  /// website — the ONE mission we keep on the client is
  /// `daily_streak`, which is baked into the app's XP model as a
  /// system reward and shouldn't be removable via the admin panel.
  /// Everything else (step goals, battle wins, weekly challenges) is
  /// now the admin's responsibility to publish.
  static const List<MissionModel> defaultDaily = [
    MissionModel(
      missionId: 'daily_streak',
      type: MissionType.daily,
      title: 'Keep Streak Alive',
      description: 'Log steps for another consecutive day',
      category: MissionCategory.streak,
      targetValue: 1,
      xpReward: 50,
      difficulty: 'easy',
    ),
  ];

  /// No default weekly challenges ship on the client — the admin
  /// publishes them via the website. If none exist yet, the missions
  /// tab renders an empty state for the "Weekly" section.
  static const List<MissionModel> defaultWeekly = <MissionModel>[];
}
