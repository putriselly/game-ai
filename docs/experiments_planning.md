# Hasil Eksperimen Tahap 4: Automated Planning untuk Boss

Dihasilkan oleh `tests/experiments_planning.gd`. Boss: Giant Bamboo (120 HP, Wind) melawan party Ninja, Flame, Knight, Monk dengan HP awal acak 70-100 % (seed tetap, 30 pertandingan per konfigurasi). Lawan (pihak player) = kebijakan tetap alpha-beta kedalaman 2, evaluasi tactical, full targeting. Planner default: A* heuristik damage + pruning, panjang rencana maks. 4, skor gain_rate, fallback alpha-beta kedalaman 4.


## 1. Validitas model planning (PlanModel vs BattleSim)

Pada setiap posisi uji: aksi applicable menurut model dibandingkan dengan `legal_actions` simulasi (full targeting); lalu untuk tiga aksi acak, state yang diprediksi `PlanModel.apply` dibandingkan dengan simulasi setelah boss bertindak dan player pass. Posisi uji diambil dari giliran boss pada 6 pertandingan planner; 8 dari 38 giliran boss terkena stun (Bump Knight) dan tidak dipakai.

| Posisi uji | Posisi fase 2 | Aksi applicable rata-rata | Himpunan aksi sama dengan simulasi | Langkah diuji | Prediksi state tepat |
|---|---|---|---|---|---|
| 30 | 13 | 7.57 | 30/30 | 90 | 90/90 (100.0 %) |

## 2. Algoritma pencarian: uniform cost (BFS) vs A* dengan heuristik goal_count / damage

Setiap posisi uji x setiap goal kandidat = satu masalah planning (panjang maks. 4, batas 1500 node diekspansi). Pruning = cabang dengan batas bawah damage melampaui sisa kedalaman dibuang. 'Optimal' dihitung pada masalah yang diselesaikan semua konfigurasi: panjang rencana sama dengan panjang terpendek yang ditemukan.

Masalah planning: 154 (goal dengan rencana pada minimal satu konfigurasi: 125; diselesaikan semua konfigurasi: 125).

| Konfigurasi | Rencana ditemukan | Berhenti karena batas node | Node diekspansi rata-rata | Node dibangkitkan rata-rata | Waktu rata-rata (ms) | Panjang rencana rata-rata (masalah bersama) | Optimal |
|---|---|---|---|---|---|---|---|
| Uniform cost (h = 0), tanpa pruning | 125/154 | 0 | 110.5 | 495.1 | 34.72 | 2.30 | 100.0 % |
| Uniform cost (h = 0) + pruning | 125/154 | 0 | 59.1 | 205.4 | 36.33 | 2.30 | 100.0 % |
| A* goal_count + pruning | 125/154 | 0 | 32.7 | 96.0 | 19.98 | 2.30 | 100.0 % |
| A* damage, tanpa pruning | 125/154 | 0 | 69.5 | 213.7 | 21.12 | 2.30 | 100.0 % |
| A* damage + pruning (default) | 125/154 | 0 | 29.3 | 87.7 | 18.80 | 2.30 | 100.0 % |

## 3. Pemilihan goal: skor gain_rate vs end_value

`decide()` dijalankan pada setiap posisi uji dengan dua cara menilai rencana. gain_rate = (V(akhir) - V(sekarang)) / panjang; end_value = V(akhir) - 3 x panjang. Kolom jenis goal = persentase posisi di mana goal jenis itu terpilih.

| Skor | Kill | Burn every hero | Fortify | Recover | Tidak ada goal | Panjang rencana rata-rata | Waktu decide (ms) |
|---|---|---|---|---|---|---|---|
| gain_rate (default) | 93.3 % | 0.0 % | 0.0 % | 6.7 % | 0.0 % | 2.10 | 103.5 |
| end_value | 100.0 % | 0.0 % | 0.0 % | 0.0 % | 0.0 % | 2.77 | 97.6 |

Kedua skor memilih goal dan panjang yang sama pada 14/30 posisi (46.7 %).


## 4. Eksekusi: replanning vs panjang rencana dan kekuatan player

Pertandingan penuh dengan otak planner. 'Replan basi' = rencana dibuang karena precondition gagal atau sisa langkah tidak lagi mencapai goal (akibat aksi player); 'lanjutan' = persentase langkah yang berasal dari rencana giliran sebelumnya.

| Konfigurasi | Win rate boss | Seri | Giliran rata-rata | Keputusan boss/game | Rencana/game | Replan basi/game | Fallback/game | Langkah lanjutan | Waktu/keputusan (ms) | Alasan replan (precondition / goal tak tercapai / selesai / goal tercapai) |
|---|---|---|---|---|---|---|---|---|---|---|
| maks. 2 langkah, player d2 | 20 % | 0 | 19.5 | 9.3 | 6.10 | 1.30 | 0.63 | 37 % | 8.6 | 0 / 39 / 95 / 0 |
| maks. 3 langkah, player d2 | 60 % | 0 | 22.0 | 10.8 | 4.97 | 0.87 | 0.00 | 45 % | 16.8 | 0 / 26 / 93 / 0 |
| maks. 4 langkah, player d2 (default) | 63 % | 0 | 22.0 | 10.8 | 4.93 | 0.87 | 0.00 | 46 % | 37.4 | 0 / 26 / 92 / 0 |
| maks. 5 langkah, player d2 | 63 % | 0 | 22.0 | 10.8 | 4.93 | 0.87 | 0.00 | 46 % | 61.7 | 0 / 26 / 92 / 0 |
| maks. 4 langkah, player d1 (greedy) | 50 % | 0 | 16.6 | 8.0 | 4.03 | 0.03 | 0.00 | 50 % | 47.9 | 0 / 1 / 90 / 0 |
| maks. 4 langkah, player d3 | 50 % | 0 | 22.0 | 10.8 | 5.03 | 0.93 | 0.03 | 44 % | 38.2 | 1 / 26 / 93 / 0 |

## 5. Otak boss: minimax vs greedy vs planner vs hybrid

Pertandingan penuh melawan player alpha-beta kedalaman 2. minimax = alpha-beta kedalaman 4 (kontrol), greedy = kedalaman 1, planner = default, hybrid = langkah pertama tiap rencana kandidat menjadi aksi akar alpha-beta kedalaman 4. Kolom skill = persentase aksi boss yang memakai skill tersebut.

| Otak | Win rate boss | Seri | Giliran rata-rata | Sisa HP boss rata-rata | Waktu/keputusan (ms) | Sap Surge | Bamboo Spear | Thorn Storm | Harden Bark | Regrow | Root Slam |
|---|---|---|---|---|---|---|---|---|---|---|---|
| minimax (alpha-beta d4) | 60 % | 0 | 23.1 | 17.7 | 30.1 | 21 % | 35 % | 0 % | 20 % | 4 % | 4 % |
| greedy (d1) | 13 % | 0 | 27.5 | 0.3 | 0.5 | 0 % | 48 % | 0 % | 12 % | 8 % | 17 % |
| planner (default) | 63 % | 0 | 22.0 | 6.3 | 38.8 | 28 % | 44 % | 0 % | 0 % | 1 % | 14 % |
| hybrid | 57 % | 0 | 20.4 | 16.3 | 74.9 | 28 % | 40 % | 0 % | 10 % | 1 % | 8 % |

## 6. Ablasi: boss tanpa prasyarat (skill datar)

Rantai setup -> payoff dihapus: Sap Surge dan Thorn Storm dibuang, Bamboo Spear selalu 10, tidak ada status enraged. Gerbang satu aksi (Harden Bark hanya saat tanpa shield, Regrow sekali di bawah 50 %) dipertahankan karena tidak membentuk struktur multi-langkah. Jika nilai planning berasal dari struktur aksi, planner pada boss datar seharusnya mendekati greedy.

Kesamaan aksi pertama planner dengan greedy pada posisi uji: boss berstruktur 7/30 (23.3 %), boss datar 10/30 (33.3 %).

| Otak | Win rate boss | Seri | Giliran rata-rata | Sisa HP boss rata-rata | Rencana/game | Langkah lanjutan | Waktu/keputusan (ms) |
|---|---|---|---|---|---|---|---|
| boss datar: greedy (d1) | 13 % | 0 | 27.5 | 0.3 | 0.00 | 0 % | 0.5 |
| boss datar: minimax (alpha-beta d4) | 50 % | 0 | 32.4 | 7.1 | 0.00 | 0 % | 21.0 |
| boss datar: planner | 33 % | 0 | 27.3 | 4.4 | 6.13 | 40 % | 6.0 |

## 7. Kesadaran diri (self-model) dan panduan model keputusan

Self-model: setiap giliran boss membandingkan state nyata dengan prediksi model relaxed (damage yang diterima, heal/shield hero, stun) dan menurunkan perkiraan sisa umur dan laju rencana patah. Self-check = replan ketika status boss sendiri berubah (turun di bawah 50 % HP / fase 2). Panduan = model keputusan (decision model) yang menjawab tiga pertanyaan atomik dalam satu request: goal (choice di antara goal yang sudah punya rencana terverifikasi), defend (ya/tidak, menentukan sikap) dan danger (ya/tidak, penilaian diri); jika probabilitas pilihan di bawah 0.30, pilihan planner dipakai. Heuristik = pengganti offline deterministik (bukan model: gain per giliran x peluang rencana selesai); Gemini = gemini-decision-1 (Gemini Decisions API, tier gratis, default), Jev = TypeSafe jev-1.14.0 (berbayar). Panduan hanya dikonsultasikan saat replan dengan >= 2 goal yang punya rencana. Monitor = setiap giliran saat rencana berjalan, model ditanya apakah rencana sebaiknya ditinggalkan (rethink, ya/tidak) dan apakah boss dalam bahaya; rethink >= 0.60 memicu replan.

| Otak | Game | Win rate boss | Seri | Giliran | Sisa HP boss | Rencana/game | Replan basi/game | Self-check/game | Konsultasi/game | Monitor/game (rethink) | Override | Ragu (planner) | Gagal | Latensi panduan (ms) | Goal dipilih |
|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|
| planner (default) | 30 | 63 % | 0 | 22.0 | 6.3 | 4.93 | 0.87 | 0.00 | 0.00 | 0.00 (0.00) | 0 % | 0 % | 0 | 0 | kill 97 %, burn_all 0 %, fortify 0 %, recover 3 % |
| planner + self-check | 30 | 63 % | 0 | 21.8 | 7.1 | 5.53 | 0.87 | 0.67 | 0.00 | 0.00 (0.00) | 0 % | 0 % | 0 | 0 | kill 98 %, burn_all 0 %, fortify 0 %, recover 2 % |
| planner + self-check + panduan heuristik | 30 | 50 % | 0 | 20.0 | 4.6 | 5.40 | 1.00 | 0.47 | 5.40 | 0.00 (0.00) | 12 % | 0 % | 0 | 0 | kill 94 %, burn_all 0 %, fortify 0 %, recover 6 % |
| planner + self-check + panduan heuristik + monitor | 30 | 50 % | 0 | 20.0 | 4.6 | 5.77 | 1.00 | 0.83 | 5.77 | 3.40 (0.37) | 11 % | 0 % | 0 | 0 | kill 95 %, burn_all 0 %, fortify 0 %, recover 5 % |

_Baris gemini tidak dijalankan (aktifkan dengan EXP_LLM=1; memanggil API tier gratis Gemini)._
_Baris jev tidak dijalankan (aktifkan dengan EXP_LLM=1; memanggil API berbayar TypeSafe)._


_Total waktu eksperimen: 227.8 detik._
