# Laporan Tahap 5: Panduan Model Keputusan dan Kesadaran Diri Boss

Proyek *game AI* (Godot 4.7). Tahap 5 dibangun di atas planner boss Tahap 4 ([laporan_tahap4.md](laporan_tahap4.md)).
Kode baru: `scripts/battle/boss_self_model.gd` (model diri) dan `scripts/battle/llm_guide.gd` (pemandu model
keputusan), dengan perubahan di `boss_brain.gd`, `boss_planner.gd`, `plan_model.gd`, `battle.gd`,
`debug_overlay.gd` dan `game.gd`. Desain: [desain_planning.md](desain_planning.md) bagian 10. Tabel hasil:
[experiments_planning.md](experiments_planning.md) bagian 7, dibuat ulang dengan:

```bash
EXP_ONLY=guide godot --headless --path . res://tests/experiments_planning_runner.tscn
```

## 1. Latar belakang

Planner Tahap 4 merencanakan di dunia *relaxed*: hero dianggap diam di antara dua aksi boss. Hal ini yang membuat
pencariannya murah (puluhan node), tetapi planner jadi buta terhadap tiga hal yang justru menentukan apakah
rencana berhasil: hero yang menyembuhkan atau memberi shield (rencana "bunuh X" dibatalkan), stun Knight
(giliran boss hilang), dan sisa umur boss sendiri (rencana 4 langkah tidak berguna bila boss kalah dalam 2 ronde).
Di eksperimen Tahap 4, 93 % goal yang dipilih adalah "kill", fortify dan burn-all tidak pernah dipilih, dan rencana
basi baru ketahuan setelah prasyaratnya gagal.

Tahap 5 menambahkan dua hal: **kesadaran diri** (boss mengukur seberapa salah modelnya sendiri dan berapa lama ia
masih hidup) dan **panduan eksternal** yang memilih goal dengan memakai informasi itu. Untuk panduan dipakai
**model keputusan** (*decision model*, "System 1"), bukan LLM generatif: model diberi *state* dan pertanyaan
berpilihan, lalu mengembalikan probabilitas tiap pilihan dalam satu *forward pass* (±0,2-0,4 detik, tanpa teks).
Bentuk ini cocok untuk tugasnya (memilih satu dari beberapa goal) dan jawabannya bisa langsung diproses kode.
Backend default adalah **Gemini Decisions API** (`gemini-decision-1`) karena punya tier gratis; TypeSafe **Jev**
(`jev-1.14.0`, berbayar) tersedia sebagai alternatif dengan format yang hampir sama.

Prinsip utamanya: **model keputusan memandu, planner memverifikasi.** Pemandu hanya bisa memilih di antara goal
yang sudah punya rencana hasil pencarian A*, dan setiap kegagalan membuat boss kembali ke pilihan planner.

## 2. Implementasi

### 2.1 Model diri (`boss_self_model.gd`)

Setelah setiap aksi boss, `expect()` menyimpan prediksi `PlanModel.apply` untuk giliran boss berikutnya (atau
`PlanModel.apply_pass` bila boss sedang stun). Pada giliran berikutnya `observe()` membandingkan prediksi itu
dengan state nyata. Karena model sudah memperhitungkan aksi boss sendiri dan burn tick, selisihnya adalah ulah hero:

| Selisih yang diukur | Estimasi yang diturunkan |
|---|---|
| HP + shield boss hilang di luar prediksi | `damage_taken_per_round` (rata-rata 3 ronde), `rounds_to_live` = (HP + shield) / laju damage |
| HP + shield hero naik di luar prediksi | `hero_recovery_beyond_model` per hero (heal, shield, atau boss meleset) |
| Giliran boss hanya bisa pass | `turns_lost_to_stun`, `stun_rate_per_turn` |
| Rencana patah / selesai / dibuang per ronde rencana berjalan | `plan_break_rate_per_round`, dengan prior 0,5 patah per 4 ronde (≈ laju yang terukur pada planner default) |

Setiap ronde, selisih tadi juga ditulis sebagai kalimat (`last_round_surprises`, mis. "I lost 10 HP/shield that my
model did not predict"). Model diri menyimpan jawaban ya/tidak terakhir dari pemandu (`danger`, `defend`) supaya
konsultasi berikutnya tahu penilaian sebelumnya.

**Self-check deterministik.** `status_change()` membandingkan status boss dengan status saat rencana dibuat. Bila
boss baru turun di bawah 50 % HP (Regrow dan goal Recover terbuka) atau fase 2 baru dimulai (Thorn Storm terbuka),
`BossBrain` replan dengan alasan `self-check: ...`, karena rencana yang sedang berjalan tidak pernah menimbang goal itu.

### 2.2 Laporan situasi

`LlmGuide.build_brief()` menyusun laporan JSON dari state abstrak, model diri, dan hasil `BossPlanner.decide()`.
Isinya diri boss (`you`), skill boss beserta alasan bila terkunci (`your_skills`), hero dan kemampuannya
(dari deskripsi skill di roster), `planner_accuracy`, rencana lama dan alasan replan, serta setiap kandidat goal.
Cuplikan laporan nyata dari pertandingan uji (giliran boss ke-4):

```json
"you": {"hp": 84, "max_hp": 120, "shield": 0, "damage_taken_per_round": 10.0, "rounds_to_live": 9,
        "turns_lost_to_stun": 0, "last_self_assessment": {"danger": 0.3, "boss_turn": 2}, ...},
"planner_accuracy": {"last_round_surprises": ["I lost 10 HP/shield that my model did not predict"],
                     "plan_break_rate_per_round": 0.1, "stun_rate_per_turn": 0.0, ...},
"current_plan": {"goal": "Kill Ninja", "reconsidering_because": "plan finished"},
"candidates": [
  {"id": "kill_2", "goal": "Kill Knight", "length": 3, "utility": 36.5, "planner_rank": 1,
   "steps": ["Bamboo Spear -> Knight", "Bamboo Spear -> Knight", "Bamboo Fury"],
   "predicted_outcome": ["Flame HP 17 -> 13", "Knight dies", "Monk HP 19 -> 11", "I HP 84 -> 82"]},
  {"id": "kill_3", "goal": "Kill Monk", "length": 2, "utility": 35.5, "planner_rank": 2,
   "steps": ["Sap Surge", "Bamboo Spear -> Monk"], "predicted_outcome": ["Monk dies", "I HP 84 -> 82"]},
  ...],
"unreachable_goals": ["Burn every hero (no plan within bound)"]
```

Untuk mendukung ini, `BossPlanner.Goal` diberi id stabil (`kill_<unit>`, `burn_all`, `fortify`, `recover`), setiap
kandidat menyimpan `end_state` rencananya, dan `BossPlanner.choose(result, id)` menukar rencana terpilih dengan
rencana kandidat lain **yang sudah diverifikasi** (id yang tidak dikenal mengembalikan pilihan planner).

### 2.3 Pertanyaan atomik dan penggabungan jawaban

Dokumentasi Gemini dan Jev sama-sama menyarankan pertanyaan sempit yang digabung di kode. Satu request memuat tiga:

| Pertanyaan | Tipe | Pilihan / kriteria | Dipakai sebagai |
|---|---|---|---|
| `goal` | choice | id goal yang punya rencana; deskripsi tiap pilihan = langkah, utilitas, peringkat planner, prediksi hasil | probabilitas tiap goal |
| `defend` | ya/tidak (`noul`) | "bertahan/memulihkan diri lebih menguntungkan daripada menyerang?" | sikap (*stance*) |
| `danger` | ya/tidak (`noul`) | "boss kalah dalam 3 ronde?" | penilaian diri (log, overlay, laporan berikutnya) |

`LlmGuide.resolve()` menggabungkan jawabannya:

1. sikap = *defend* bila P(defend) ≥ 0,5, selain itu *attack*;
2. kumpulan goal = goal yang sesuai sikap (fortify/recover untuk *defend*, kill/burn-all untuk *attack*), atau semua
   goal bila tidak ada yang sesuai;
3. goal = probabilitas tertinggi di kumpulan itu; keyakinan = probabilitasnya dinormalisasi dalam kumpulan;
4. bila keyakinan < `min_confidence` (0,3), jawabannya ditandai "ragu" dan boss memakai pilihan planner.

Pemandu hanya ditanya saat replan dengan minimal dua goal yang punya rencana (dengan satu goal tidak ada yang dipilih).

### 2.4 Pemantauan per giliran

Dengan `BossBrain.monitor`, setiap giliran ketika rencana akan dilanjutkan tanpa replan, boss bertanya
`rethink` ("tinggalkan rencana sekarang dan pilih goal baru?") dan `danger` atas laporan yang memuat rencana
berjalan, sisa langkah, dan prediksi hasilnya (`build_monitor_brief`). P(rethink) ≥ 0,6 memicu replan dengan
alasan `self-check: guide doubts the plan (rethink 85%)`, lalu goal baru ditanyakan seperti biasa. Dengan begitu
kesadaran diri boss aktif setiap giliran, bukan hanya saat rencana selesai atau patah.

### 2.5 Integrasi ke otak boss dan battle

`BossBrain.decide()` tetap sinkron (dipakai tes dan eksperimen; hanya backend offline yang dikonsultasikan di sini),
sedangkan `decide_async()` menunggu jawaban jaringan dan dipakai `Battle.NpcTurn._run_boss`. Urutan per giliran:
observasi model diri → monitoring keputusan (`_why_replan`, termasuk self-check) → monitor pemandu bila rencana
berlanjut → bila replan: `planner.decide()` lalu konsultasi goal → `planner.choose()` → mainkan langkah pertama →
`expect()` untuk giliran berikutnya. Penghitung baru: `consults`, `guide_overrides`, `guide_deferrals`,
`guide_failures`, `self_checks`, `monitor_checks`, `monitor_rethinks`.

Di game, log battle menampilkan jawaban pemandu (mis. `Guide (heuristic, 0 ms): Kill Monk (p 1.00), danger 33%`).
Overlay F1 mendapat kontrol Guide, Min conf, Monitor dan Self-check, serta baris model diri, self-check, dan
pemandu (Gambar 1-2). Panel overlay sekarang melebar ke kiri sehingga tidak lagi terpotong di tepi layar.

### 2.6 Klien HTTP

| | Gemini Decisions (default) | Jev |
|---|---|---|
| Endpoint | `POST https://generativelanguage.googleapis.com/v1beta/decisions` | `POST https://api.typesafe.ai/v1/systemone` |
| Autentikasi | header `x-goog-api-key`, env `GEMINI_API_KEY` | `Authorization: Bearer`, env `TYPESAFE_API_KEY` |
| Body | `model`, `input` (laporan sebagai teks JSON), `questions` | `model`, `state` (objek JSON), `questions` |
| Kriteria ya/tidak | `true_description` / `false_description` | `true` / `false` |
| Error | `{"error": {"code", "message"}}` | `{"detail": ...}` |

Jawaban kedua API berbentuk sama (`answers.goal.choice/probabilities/confidence`, `answers.<noul>.noul`), jadi satu
parser dipakai untuk keduanya. Request dikirim dengan `HTTPRequest` dari scene battle (timeout 10 detik). HTTP 429/5xx
dicoba ulang maksimal dua kali dengan jeda `Retry-After` atau 1 → 2 detik (maks. 5 detik), karena tier gratis Gemini
dibatasi per menit. Kunci hanya dibaca dari environment, tidak pernah masuk body atau transkrip; setiap konsultasi
dicatat di `user://llm_guide_log.jsonl`. Tanpa kunci, pemandu langsung gagal tanpa mengirim apa pun.

**Rantai cadangan.** Tanpa kunci / jaringan gagal / timeout / jawaban bukan JSON / goal di luar kandidat / HTTP error
→ pilihan planner; keyakinan rendah → pilihan planner; tidak ada goal dengan rencana → minimax (seperti Tahap 4).
Boss tidak pernah menunggu tanpa batas dan tidak pernah memainkan aksi yang tidak diverifikasi.

## 3. Pengujian dan hasil

### 3.1 Tes otomatis

`godot --headless --path . res://tests/test_runner.tscn` menjalankan **260 pemeriksaan, semuanya lulus**. Tes tidak
pernah memanggil jaringan: `boss_guide` dipaksa `off`, dan API dipalsukan lewat `LlmGuide.transport`. Yang diuji:

- model diri: selisih 12 HP pada boss dan heal 5 HP pada hero terbaca, `rounds_to_live` benar, giliran stun terhitung,
  self-check saat turun di bawah 50 % HP membuka goal Recover, tanpa self-check rencana berlanjut;
- id goal unik dan `choose()` hanya menukar ke rencana terverifikasi;
- isi laporan (skill terkunci beserta alasan, kemampuan hero, prediksi "Monk dies");
- format request Jev dan Gemini (endpoint, header, nama kriteria, kunci tidak ada di body);
- parsing jawaban kedua API, termasuk goal di luar kandidat, jawaban kosong, HTTP 422/400/529, body bukan JSON;
- penggabungan: sikap *attack*/*defend* menyaring goal, distribusi datar → ragu → planner;
- jalur asinkron: goal pemandu diadopsi dan dihitung sebagai override, langkah pertamanya legal, giliran berikutnya
  melanjutkan rencana tanpa konsultasi baru, HTTP 529 → pilihan planner, 429 dicoba ulang lalu menyerah setelah 3 kali,
  port lokal tertutup → kegagalan jaringan nyata lewat `HTTPRequest`, tanpa kunci → gagal seketika;
- monitor: jawaban *keep* melanjutkan rencana, *rethink* 0,85 memicu replan dan konsultasi goal baru;
- satu pertandingan penuh di scene asli dengan pemandu heuristik, self-check dan monitor.

### 3.2 Uji di game

`GUIDE=heuristic SHOTS=<folder> godot --path . res://tests/screenshot_runner.tscn` memainkan boss battle di jendela
nyata (pihak hero = alpha-beta kedalaman 2) dan menyimpan screenshot tiap keputusan boss.

![Gambar 1](figures/tahap5/overlay_guide_override.png)

**Gambar 1** Giliran boss ke-3: rencana sebelumnya selesai, planner memilih Kill Knight, pemandu memilih Kill Monk
(rencana 2 langkah). Baris "Self" menunjukkan model diri: 84/120 HP, 10 damage/ronde, ±9 ronde lagi.

![Gambar 2](figures/tahap5/overlay_self_check.png)

**Gambar 2** Giliran boss ke-6: boss tinggal 28/120 HP (±2 ronde lagi, danger 99 %). Sisa rencana Kill Knight
2 langkah masih muat dalam sisa umur, jadi monitor memutuskan *keep plan*.

### 3.3 Eksperimen

Lawan = alpha-beta kedalaman 2, 30 pertandingan per konfigurasi, seed sama dengan Tahap 4.

**Tabel 2 Kesadaran diri dan pemandu (offline)**

| Otak boss | Win rate boss | Sisa HP boss | Replan basi/game | Self-check/game | Override | Monitor/game (rethink) |
|---|---|---|---|---|---|---|
| planner (Tahap 4) | 63 % | 6,3 | 0,87 | 0 | - | - |
| + self-check | 63 % | 7,1 | 0,87 | 0,67 | - | - |
| + self-check + pemandu heuristik | 50 % | 4,6 | 1,00 | 0,47 | 12 % | - |
| + self-check + pemandu heuristik + monitor | 50 % | 4,6 | 1,00 | 0,83 | 11 % | 3,40 (0,37) |
| + self-check + pemandu Gemini + monitor | belum diukur | | | | | |

Pembacaan:

- **Self-check deterministik tidak mengubah hasil.** Pemicu ini aktif 0,67 kali per pertandingan, tetapi saat
  menimbang ulang, planner hampir selalu memilih goal kill lagi (Recover hanya 2 % dari goal yang dipilih),
  sehingga win rate tetap 63 %.
- **Pemandu heuristik justru menurunkan win rate 13 poin.** Aturannya (gain per ronde × peluang rencana selesai,
  dipotong bila rencana lebih panjang dari sisa umur) memilih rencana yang lebih pendek (bunuh Monk/Ninja dalam 2
  langkah, bukan Knight dalam 3) dan Recover saat sisa umur ≤ 3 ronde. Keputusan yang tampak masuk akal satu per
  satu ini ternyata lebih buruk daripada utilitas planner: Knight adalah hero terbesar dan sumber stun, dan Regrow
  di akhir hanya menunda kekalahan. Prior laju patah sempat 25 % (win rate 12 % pada 8 pertandingan); setelah
  disamakan dengan laju terukur (12,5 %) hasilnya 50 %, lalu aturan tidak disetel lagi supaya tidak *overfit*.
- **Monitor heuristik** membuang 0,37 rencana per pertandingan tanpa mengubah hasil.
- Heuristik bukan model; ia hanya pembanding offline. Baris Gemini dijalankan dengan
  `EXP_LLM=1 GEMINI_API_KEY=... EXP_ONLY=guide godot --headless --path . res://tests/experiments_planning_runner.tscn`
  (8 pertandingan, ±75 panggilan, masih dalam batas tier gratis). Pembandingnya baris planner (63 %).

## 4. Kesimpulan

1. Boss kini punya **model diri** yang menghitung kesalahan model planning-nya sendiri dari selisih prediksi dan
   kenyataan: damage yang diterima, sisa umur, heal hero, stun, dan laju rencana patah. Informasi ini sebelumnya
   tidak dimiliki planner relaxed.
2. **Model keputusan** (Gemini Decisions, gratis; Jev sebagai alternatif) dipasang sebagai pemandu dengan tiga
   pertanyaan atomik yang digabung di kode, plus monitor per giliran. Pemandu hanya memilih di antara rencana
   terverifikasi, dan setiap kegagalan kembali ke planner, sehingga perilaku boss tetap aman dan dapat diuji.
3. Eksperimen offline menunjukkan bahwa "kesadaran diri" berbasis aturan sederhana tidak otomatis memperbaiki boss
   (63 % → 50 %). Nilai pemandu harus diukur, bukan diasumsikan; infrastruktur pengukurannya (baris API di
   eksperimen 7, transkrip konsultasi) sudah tersedia.

## 5. Batasan dan saran

- Pemandu Gemini/Jev **belum diukur dengan API asli** karena belum ada kunci di mesin pengembangan. Format request
  dan response mengikuti dokumentasi resmi dan diuji dengan API palsu; panggilan nyata pertama adalah uji sebenarnya.
- Ambang `min_confidence` (0,3) dan `rethink` (0,6) belum dikalibrasi. Dokumentasi Gemini menyarankan kalibrasi dari
  contoh berlabel; transkrip `llm_guide_log.jsonl` bisa dipakai sebagai bahan.
- Pertanyaan pilihan selalu membagi probabilitas ke pilihan yang ada walaupun tidak ada yang cocok; di sini aman
  karena semua pilihan adalah rencana valid, tetapi keyakinan rendah tetap dikembalikan ke planner.
- Tier gratis Gemini dibatasi (±200 request/menit) dan datanya boleh dipakai Google untuk perbaikan produk; yang
  dikirim hanya state game.
- Saran lanjutan: jalankan baris Gemini (dan Jev bila tersedia), kalibrasi kedua ambang dari transkrip, lalu coba
  pertanyaan tambahan yang langsung menyasar kelemahan terukur Tahap 4 (mis. "apakah Monk akan menyembuhkan target?").
