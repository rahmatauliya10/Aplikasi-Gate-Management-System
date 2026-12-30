<template>
  <div class="space-y-5 pb-10 min-w-0">
    <PageHeader title="Kesehatan Sistem" subtitle="Pemantauan Operasional Baca-Saja (ADMIN)" />

    <!-- Feature Flag Disabled State -->
    <div
      v-if="!featureEnabled"
      data-testid="sh-feature-disabled"
      class="p-6 rounded-2xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 shadow-sm flex items-start gap-3"
    >
      <span class="material-icons text-2xl text-slate-500 shrink-0">visibility_off</span>
      <div class="space-y-1">
        <h2 class="text-sm font-bold text-slate-900 dark:text-white">Fitur Kesehatan Sistem Belum Diaktifkan</h2>
        <p class="text-xs text-slate-600 dark:text-slate-400">
          Dashboard pemantauan sedang nonaktif secara default (<code>VITE_SYSTEM_HEALTH_ENABLED=false</code>). Tidak ada permintaan data yang dikirim ke server.
        </p>
      </div>
    </div>

    <!-- Non-ADMIN Access Denied State -->
    <div
      v-else-if="!isAuthorizedAdmin"
      data-testid="sh-access-denied"
      class="p-6 rounded-2xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 flex items-start gap-3"
    >
      <span class="material-icons text-2xl text-rose-600 dark:text-rose-400 shrink-0">block</span>
      <div class="space-y-1">
        <h2 class="text-sm font-bold text-rose-900 dark:text-rose-100">Akses Khusus Administrator</h2>
        <p class="text-xs text-rose-800 dark:text-rose-200">
          Halaman Kesehatan Sistem hanya dapat diakses oleh pengguna dengan peran ADMIN yang sedang masuk.
        </p>
      </div>
    </div>

    <!-- Main Read-Only Dashboard -->
    <template v-else>
      <!-- Control Toolbar -->
      <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-3 p-3.5 sm:p-4 rounded-2xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 shadow-sm">
        <div class="flex flex-wrap items-center gap-x-4 gap-y-1 text-[11px] text-slate-600 dark:text-slate-400">
          <span class="inline-flex items-center gap-1.5 font-semibold text-slate-800 dark:text-slate-200">
            <span class="material-icons text-sm text-[#4A8BDF]">schedule</span>
            Pembaruan terakhir: <span data-testid="sh-last-updated">{{ summary?.generatedAtText || 'Belum dimuat' }}</span>
          </span>
          <span class="inline-flex items-center gap-1 px-2 py-0.5 rounded-md bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-300 font-bold text-[10px] border border-slate-200 dark:border-slate-700">
            <span class="material-icons text-xs">lock</span>
            Mode Baca-Saja
          </span>
          <span v-if="autoRefreshEnabled && !pollingStopped" class="text-[10px] text-slate-500 dark:text-slate-400">
            Auto-refresh 60 detik (jeda otomatis saat tab tidak aktif)
          </span>
          <span v-else-if="pollingStopped" class="text-[10px] font-semibold text-amber-700 dark:text-amber-400">
            Auto-refresh dihentikan sementara
          </span>
        </div>

        <div class="flex flex-wrap items-center gap-2 shrink-0">
          <button
            type="button"
            data-testid="sh-toggle-polling"
            @click="toggleAutoRefresh"
            class="px-3 py-1.5 rounded-xl border text-[11px] font-bold transition-colors flex items-center gap-1"
            :class="autoRefreshEnabled && !pollingStopped
              ? 'bg-emerald-50 border-emerald-200 text-emerald-800 dark:bg-emerald-950/40 dark:border-emerald-800 dark:text-emerald-300'
              : 'bg-slate-50 border-slate-200 text-slate-700 dark:bg-slate-800 dark:border-slate-700 dark:text-slate-300'"
          >
            <span class="material-icons text-sm">{{ autoRefreshEnabled && !pollingStopped ? 'sync' : 'sync_disabled' }}</span>
            {{ autoRefreshEnabled && !pollingStopped ? 'Auto ON' : 'Auto OFF' }}
          </button>
          <button
            type="button"
            data-testid="sh-manual-refresh"
            :disabled="isSummaryLoading"
            @click="refreshAll"
            class="px-3.5 py-1.5 rounded-xl bg-[#4A8BDF] hover:bg-[#3A6ABF] text-white text-[11px] font-bold transition-colors flex items-center gap-1.5 disabled:opacity-50"
          >
            <span class="material-icons text-sm" :class="isSummaryLoading ? 'animate-spin' : ''">refresh</span>
            Muat Ulang
          </button>
        </div>
      </div>

      <!-- Summary Error Banner -->
      <div
        v-if="summaryError"
        role="alert"
        data-testid="sh-summary-error"
        class="p-4 rounded-2xl border border-rose-200 dark:border-rose-800 bg-rose-50/90 dark:bg-rose-950/30 text-rose-900 dark:text-rose-100 flex flex-col sm:flex-row sm:items-center justify-between gap-3"
      >
        <div class="flex items-start gap-2.5">
          <span class="material-icons text-xl text-rose-600 dark:text-rose-400 shrink-0 mt-0.5">error_outline</span>
          <div class="text-xs">
            <div class="font-bold">Gagal Memuat Ringkasan Kesehatan Sistem</div>
            <p class="mt-0.5">{{ summaryError.message }}</p>
          </div>
        </div>
        <button
          v-if="!summaryError.stopPolling"
          type="button"
          data-testid="sh-retry-btn"
          @click="refreshAll"
          class="px-3.5 py-2 rounded-xl bg-rose-600 hover:bg-rose-500 text-white text-xs font-bold shrink-0"
        >
          Coba Lagi
        </button>
      </div>

      <!-- Top Operational Impact & Status Strip -->
      <div
        v-if="summary"
        data-testid="sh-overall-banner"
        :class="['p-4 sm:p-5 rounded-2xl border shadow-sm space-y-3', summary.overallMeta.bannerClass]"
      >
        <div class="flex flex-col lg:flex-row lg:items-center justify-between gap-3">
          <div class="flex items-start gap-3 min-w-0">
            <span class="material-icons text-2xl sm:text-3xl shrink-0 mt-0.5" :class="summary.overallMeta.textClass">
              {{ summary.overallMeta.icon }}
            </span>
            <div class="min-w-0">
              <div class="flex flex-wrap items-center gap-2">
                <span class="text-xs font-black uppercase tracking-wider">Status Kesehatan Keseluruhan</span>
                <span
                  data-testid="sh-overall-badge"
                  :class="['px-2.5 py-0.5 rounded-md text-[11px] font-bold inline-flex items-center gap-1', summary.overallMeta.solidBadgeClass]"
                >
                  {{ summary.overallMeta.label }} ({{ summary.overallMeta.code }})
                </span>
                <span
                  data-testid="sh-dq-badge"
                  :class="['px-2 py-0.5 rounded-md border text-[10px] font-bold inline-flex items-center gap-1', summary.dataQuality.meta.badgeClass]"
                >
                  Kualitas Data: {{ summary.dataQuality.meta.label }} ({{ summary.dataQuality.overall }})
                </span>
              </div>
              <p class="text-xs mt-1 opacity-90">{{ summary.overallReason }}</p>
            </div>
          </div>
        </div>

        <!-- Top Impact Summary -->
        <div
          v-if="summary.topImpact"
          data-testid="sh-top-impact"
          class="p-3.5 rounded-xl bg-white/80 dark:bg-slate-900/60 border border-slate-200/80 dark:border-slate-700 grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-3 text-xs text-slate-800 dark:text-slate-100"
        >
          <div class="lg:col-span-2 min-w-0">
            <div class="flex flex-wrap items-center gap-1.5 mb-1">
              <span class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Masalah Paling Berdampak</span>
              <span :class="['px-1.5 py-0.5 rounded border text-[10px] font-bold', summary.topImpact.priority.badgeClass]">
                {{ summary.topImpact.priority.label }}
              </span>
            </div>
            <div class="font-bold">{{ summary.topImpact.summary }}</div>
            <div class="text-[11px] text-slate-600 dark:text-slate-300 mt-0.5">
              Sejak: {{ summary.topImpact.sinceText }}
            </div>
          </div>
          <div>
            <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400 mb-1">PIC Penanganan</div>
            <div class="font-semibold">{{ summary.topImpact.pic }}</div>
            <div v-if="summary.topImpact.runbookRef" class="text-[10px] font-mono text-slate-500 dark:text-slate-400 mt-0.5">
              Runbook: {{ summary.topImpact.runbookRef }}
            </div>
          </div>
          <div>
            <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400 mb-1">Tindakan Pertama</div>
            <div class="text-[11px]">{{ summary.topImpact.firstAction }}</div>
          </div>
        </div>
      </div>

      <!-- Navigation Tabs (5 Tabs) -->
      <div class="bg-white dark:bg-slate-900 rounded-2xl border border-slate-200 dark:border-slate-800 shadow-sm overflow-hidden">
        <div role="tablist" class="flex border-b border-slate-200 dark:border-slate-800 px-2 sm:px-4 pt-2 gap-1 sm:gap-2 overflow-x-auto bg-slate-50/50 dark:bg-slate-800/30">
          <button
            v-for="tab in TABS"
            :key="tab.id"
            role="tab"
            type="button"
            :aria-selected="activeTab === tab.id"
            :data-testid="'sh-tab-' + tab.id"
            @click="switchTab(tab.id)"
            :class="[
              'px-3 sm:px-4 py-2.5 text-[11px] sm:text-xs font-bold border-b-2 transition-colors flex items-center gap-1.5 whitespace-nowrap shrink-0',
              activeTab === tab.id
                ? 'border-[#4A8BDF] text-[#3A6ABF] dark:text-[#66A2E1]'
                : 'border-transparent text-slate-500 hover:text-slate-800 dark:text-slate-400 dark:hover:text-slate-200'
            ]"
          >
            <span class="material-icons text-base">{{ tab.icon }}</span>
            {{ tab.label }}
          </button>
        </div>

        <div class="p-4 sm:p-6">
          <!-- Loading State -->
          <div
            v-if="isSummaryLoading && !summary"
            data-testid="sh-loading-state"
            class="py-10 flex items-center justify-center gap-3 text-slate-600 dark:text-slate-300 text-xs font-semibold"
          >
            <span class="material-icons text-xl animate-spin">refresh</span>
            Memuat data kesehatan sistem...
          </div>

          <!-- Empty initial fallback -->
          <div
            v-else-if="!summary && !summaryError"
            class="py-10 text-center text-xs text-slate-500 dark:text-slate-400"
          >
            Belum ada data kesehatan sistem yang tersedia.
          </div>

          <!-- TAB 1: RINGKASAN -->
          <div v-else-if="activeTab === 'ringkasan' && summary" class="space-y-5">
            <!-- Data quality warning -->
            <div
              v-if="summary.dataQuality.overall !== 'HEALTHY'"
              class="px-3.5 py-2.5 rounded-xl border text-xs flex items-start gap-2"
              :class="summary.dataQuality.overall === 'STALE'
                ? 'bg-orange-50/80 dark:bg-orange-950/30 border-orange-200 dark:border-orange-800 text-orange-900 dark:text-orange-200'
                : 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-200'"
            >
              <span class="material-icons text-base shrink-0 mt-0.5">{{ summary.dataQuality.meta.icon }}</span>
              <span>{{ summary.dataQuality.warningText || 'Kualitas data monitoring perlu ditinjau.' }}</span>
            </div>

            <!-- 3 Summary Dimension Cards -->
            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Layanan Aktif</div>
                <div class="mt-2 flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', serviceView.statusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ serviceView.statusMeta.icon }}</span>
                    {{ serviceView.statusMeta.label }}
                  </span>
                </div>
                <div class="text-xs text-slate-700 dark:text-slate-300 font-semibold mt-2">{{ serviceView.coreSummaryText }}</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">P95 API: {{ serviceView.latency.valueText }}</div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Perlindungan Data</div>
                <div class="mt-2 flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.overallMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ summary.backupView.overallMeta.icon }}</span>
                    {{ summary.backupView.overallMeta.label }}
                  </span>
                </div>
                <div class="text-xs text-slate-700 dark:text-slate-300 font-semibold mt-2">
                  Auto: {{ summary.backupView.automaticBackup.age.text }}
                </div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                  Lokal: {{ summary.backupView.localRecoveryPoint.age.text }} ({{ summary.backupView.localRecoveryPoint.backupTypeLabel }})
                </div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Versi Aplikasi</div>
                <div class="mt-2 flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.statusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ releaseView.statusMeta.icon }}</span>
                    {{ releaseView.statusMeta.label }}
                  </span>
                </div>
                <div class="text-[11px] font-mono text-slate-700 dark:text-slate-300 mt-2 truncate">
                  Pointer: {{ releaseView.activePointerSha ? releaseView.activePointerSha.slice(0, 12) : 'Belum diketahui' }}
                </div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                  Digest berjalan: {{ releaseView.runningDigestLabel }}
                </div>
              </div>
            </div>

            <!-- Trend Chart Panel -->
            <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 space-y-3">
              <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-2">
                <div>
                  <h3 class="text-xs font-bold uppercase tracking-wider text-slate-900 dark:text-white flex items-center gap-1.5">
                    <span class="material-icons text-sm text-[#4A8BDF]">show_chart</span>
                    Grafik Tren Operasional
                  </h3>
                  <p class="text-[11px] text-slate-500 dark:text-slate-400">
                    Trafik probe dipisahkan. Interval tanpa trafik ditampilkan kosong (tidak diinterpolasi).
                  </p>
                </div>
                <div class="flex flex-wrap gap-1.5">
                  <button
                    v-for="r in TREND_RANGES"
                    :key="r.value"
                    type="button"
                    :data-testid="'sh-range-' + r.value"
                    @click="selectTrendRange(r.value)"
                    :class="[
                      'px-2.5 py-1 rounded-lg text-[11px] font-bold border transition-colors',
                      selectedRange === r.value
                        ? 'bg-[#4A8BDF] text-white border-[#4A8BDF]'
                        : 'bg-slate-50 dark:bg-slate-800 text-slate-700 dark:text-slate-300 border-slate-200 dark:border-slate-700 hover:bg-slate-100 dark:hover:bg-slate-700'
                    ]"
                  >
                    {{ r.label }}
                  </button>
                </div>
              </div>

              <div v-if="isTrendsLoading" class="py-8 text-center text-xs text-slate-500 dark:text-slate-400">
                Memuat data tren...
              </div>
              <div v-else-if="trendsError" data-testid="sh-trends-error" class="p-3 rounded-xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 text-xs text-rose-800 dark:text-rose-200 flex items-center justify-between gap-2">
                <span>{{ trendsError.message }}</span>
                <button type="button" @click="fetchTrends()" class="font-bold underline shrink-0">Coba Lagi</button>
              </div>
              <div v-else-if="!trends || trends.series.length === 0" data-testid="sh-trends-empty" class="py-8 text-center text-xs text-slate-500 dark:text-slate-400 bg-slate-50 dark:bg-slate-800/40 rounded-xl border border-dashed border-slate-300 dark:border-slate-700">
                Riwayat grafik belum tersedia untuk rentang ini. Tidak ada data fiktif yang dibuat.
              </div>
              <div v-else class="grid grid-cols-1 lg:grid-cols-2 gap-4">
                <div
                  v-for="s in trends.series"
                  :key="s.logicalId"
                  class="p-3.5 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2"
                >
                  <div class="flex items-center justify-between gap-2">
                    <span class="text-xs font-bold text-slate-900 dark:text-white">{{ s.label }}</span>
                    <span class="text-[10px] font-mono text-slate-500 dark:text-slate-400">{{ s.unit }}</span>
                  </div>
                  <template v-if="trendChart(s).hasNumericData">
                    <svg viewBox="0 0 600 140" class="w-full h-32 text-[#4A8BDF]" role="img" :aria-label="'Grafik tren ' + s.label">
                      <line x1="16" y1="124" x2="584" y2="124" stroke="currentColor" stroke-opacity="0.15" stroke-width="1" />
                      <line x1="16" y1="16" x2="584" y2="16" stroke="currentColor" stroke-opacity="0.15" stroke-width="1" stroke-dasharray="4 4" />
                      <polyline
                        v-for="(seg, idx) in trendChart(s).segments"
                        :key="idx"
                        :points="seg"
                        fill="none"
                        stroke="currentColor"
                        stroke-width="2.5"
                        stroke-linecap="round"
                        stroke-linejoin="round"
                      />
                      <circle
                        v-for="(dot, dIdx) in trendChart(s).dots"
                        :key="dIdx"
                        :cx="dot.x"
                        :cy="dot.y"
                        r="3"
                        fill="currentColor"
                      />
                    </svg>
                    <div class="flex items-center justify-between text-[10px] text-slate-500 dark:text-slate-400">
                      <span>Min: {{ trendChart(s).minVal }} {{ s.unit }}</span>
                      <span>Maks: {{ trendChart(s).maxVal }} {{ s.unit }}</span>
                    </div>
                  </template>
                  <div v-else data-testid="sh-trends-no-traffic" class="py-6 text-center text-[11px] text-slate-500 dark:text-slate-400 bg-white dark:bg-slate-900 rounded-lg border border-dashed border-slate-200 dark:border-slate-700">
                    Tidak ada trafik bisnis pada interval ini (nilai tidak diisi angka fiktif).
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 2: LAYANAN -->
          <div v-else-if="activeTab === 'layanan' && summary" class="space-y-5">
            <div class="flex flex-wrap items-center justify-between gap-2 p-3.5 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
              <div class="flex items-center gap-2">
                <span :class="['inline-flex items-center gap-1 px-2.5 py-0.5 rounded-md border text-[11px] font-bold', serviceView.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ serviceView.statusMeta.icon }}</span>
                  {{ serviceView.statusMeta.label }}
                </span>
                <span class="text-xs font-bold text-slate-800 dark:text-slate-200">{{ serviceView.coreSummaryText }}</span>
              </div>
              <span class="text-[11px] text-slate-500 dark:text-slate-400">
                Tidak membaca status langsung dari Docker.
              </span>
            </div>

            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3.5">
              <div
                v-for="svc in serviceView.coreRows"
                :key="svc.name"
                class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800"
              >
                <div class="text-xs font-bold text-slate-900 dark:text-white">{{ svc.name }}</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', svc.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ svc.statusMeta.icon }}</span>
                  {{ svc.statusMeta.label }}
                </span>
                <p class="text-[11px] text-slate-500 dark:text-slate-400 mt-1.5">{{ svc.detail }}</p>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <!-- Migrator -->
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-300">Migrator (Tugas Satu Kali)</h4>
                <div v-if="serviceView.migratorRows.length === 0" class="text-xs text-slate-500 dark:text-slate-400">Belum diketahui</div>
                <div v-for="job in serviceView.migratorRows" :key="job.logicalId" class="space-y-1">
                  <div class="text-xs font-semibold text-slate-900 dark:text-white">{{ job.logicalId }}</div>
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', job.statusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ job.statusMeta.icon }}</span>
                    {{ job.label }}
                  </span>
                </div>
              </div>

              <!-- Upload Readiness -->
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-300">Upload Readiness</h4>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', serviceView.uploadReadiness.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ serviceView.uploadReadiness.statusMeta.icon }}</span>
                  {{ serviceView.uploadReadiness.statusMeta.label }}
                </span>
                <div class="text-[11px] text-slate-600 dark:text-slate-300 space-y-0.5">
                  <div>Status tulis: <strong>{{ serviceView.uploadReadiness.writableText }}</strong></div>
                  <div>Diukur: {{ serviceView.uploadReadiness.measuredAtText }}</div>
                  <div>Berlaku hingga: {{ serviceView.uploadReadiness.validUntilText }}</div>
                </div>
              </div>

              <!-- API Latency P95 -->
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-300">Performa &amp; P95 API</h4>
                <div class="text-base font-black text-slate-900 dark:text-white">{{ serviceView.latency.valueText }}</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300 space-y-0.5">
                  <div>Permintaan bisnis: {{ serviceView.latency.businessRequestCountText }}</div>
                  <div>Permintaan probe (terpisah): {{ serviceView.latency.probeRequestCountText }}</div>
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 3: BACKUP & DR (Read-Only, Reuses backupStatus.js) -->
          <div v-else-if="activeTab === 'backup' && summary" class="space-y-4">
            <div class="flex flex-wrap items-center justify-between gap-2 px-3.5 py-2.5 rounded-xl border text-xs" :class="summary.backupView.overallMeta.bannerClass">
              <div class="flex items-center gap-2 font-bold">
                <span class="material-icons text-base">{{ summary.backupView.overallMeta.icon }}</span>
                <span>Status Perlindungan Data: {{ summary.backupView.overallMeta.label }} ({{ summary.backupView.overallMeta.code }})</span>
              </div>
              <span class="text-[11px] font-semibold">Mode baca-saja · Tanpa restore otomatis</span>
            </div>

            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-3.5">
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Target RPO Resmi</div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1">{{ summary.backupView.targetRpoHours }} Jam</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400">Target interval 6 jam</div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="flex items-center justify-between gap-1">
                  <span class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Backup Otomatis Terakhir</span>
                  <span v-if="summary.backupView.automaticBackup.isOverdue" class="px-1.5 py-0.5 rounded border text-[10px] font-bold bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800">
                    Terlambat
                  </span>
                </div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1">{{ summary.backupView.automaticBackup.age.text }}</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400">{{ summary.backupView.automaticBackup.latestAttemptAt }}</div>
                <div v-if="summary.backupView.automaticBackup.overdueText" class="text-[11px] font-semibold text-amber-700 dark:text-amber-400 mt-0.5">
                  Keterlambatan otomatis: {{ summary.backupView.automaticBackup.overdueText }}
                </div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Backup Manual Terakhir</div>
                <div class="text-sm font-bold text-slate-900 dark:text-white mt-1">{{ summary.backupView.latestManualAttempt.timestamp }}</div>
                <span :class="['mt-1 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(summary.backupView.latestManualAttempt.status).badgeClass]">
                  {{ getStatusMeta(summary.backupView.latestManualAttempt.status).label }}
                </span>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Titik Pemulihan Lokal Sah</div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1">{{ summary.backupView.localRecoveryPoint.age.text }}</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400">{{ summary.backupView.localRecoveryPoint.timestamp }}</div>
                <div class="text-[10px] text-slate-600 dark:text-slate-300 mt-0.5">Jenis: {{ summary.backupView.localRecoveryPoint.backupTypeLabel }}</div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Status Pembuatan Lokal &amp; Salinan NAS</div>
                <div class="mt-2 flex flex-wrap gap-1.5">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', summary.backupView.localStatusMeta.badgeClass]">
                    Lokal: {{ summary.backupView.localStatusMeta.label }}
                  </span>
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', summary.backupView.nasStatusMeta.badgeClass]">
                    NAS: {{ summary.backupView.nasStatusMeta.label }}
                  </span>
                </div>
                <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">Sumber dashboard tidak memindai filesystem lokal/NAS secara langsung.</div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Integritas Checksum &amp; HMAC</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.integrityMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ summary.backupView.integrityMeta.icon }}</span>
                  {{ summary.backupView.integrityMeta.label }}
                </span>
                <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1">{{ summary.backupView.integrityNote }}</div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Salinan Fisik Independen</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.independentCopyMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ summary.backupView.independentCopyMeta.icon }}</span>
                  {{ summary.backupView.independentCopyMeta.label }}
                </span>
                <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1">{{ summary.backupView.independentCopyNote }}</div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 sm:col-span-2">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Pengujian Pemulihan &amp; Tata Kelola RTO</div>
                <div class="mt-1.5 flex flex-wrap items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.restoreDrillMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ summary.backupView.restoreDrillMeta.icon }}</span>
                    {{ summary.backupView.restoreDrillMeta.label }}
                  </span>
                  <span class="text-xs text-slate-700 dark:text-slate-300">
                    Waktu uji: {{ summary.backupView.restoreDrillDate }} · Durasi aktual: <strong>{{ summary.backupView.restoreDrillDurationText }}</strong>
                  </span>
                </div>
                <div class="text-[11px] italic text-slate-500 dark:text-slate-400 mt-1.5">{{ summary.backupView.rtoProposedNote }}</div>
              </div>
            </div>
          </div>

          <!-- TAB 4: KEJADIAN -->
          <div v-else-if="activeTab === 'kejadian'" class="space-y-4">
            <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-3">
              <div class="flex flex-wrap items-center gap-2">
                <select
                  v-model="eventStatusFilter"
                  aria-label="Filter status kejadian"
                  data-testid="sh-events-status-filter"
                  @change="onEventFilterChange"
                  class="px-3 py-1.5 rounded-xl text-xs font-semibold bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-800 dark:text-slate-200"
                >
                  <option v-for="opt in EVENT_STATUS_FILTERS" :key="opt.value" :value="opt.value">{{ opt.label }}</option>
                </select>
                <select
                  v-model="eventPriorityFilter"
                  aria-label="Filter prioritas kejadian"
                  data-testid="sh-events-priority-filter"
                  @change="onEventFilterChange"
                  class="px-3 py-1.5 rounded-xl text-xs font-semibold bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 text-slate-800 dark:text-slate-200"
                >
                  <option v-for="opt in EVENT_PRIORITY_FILTERS" :key="opt.value" :value="opt.value">{{ opt.label }}</option>
                </select>
              </div>
              <span class="text-[11px] text-slate-500 dark:text-slate-400 px-2.5 py-1 rounded-lg bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                Aksi ACKNOWLEDGE &amp; RESOLVE belum tersedia (mode baca-saja).
              </span>
            </div>

            <div v-if="isEventsLoading" class="py-8 text-center text-xs text-slate-500 dark:text-slate-400">
              Memuat daftar kejadian...
            </div>
            <div v-else-if="eventsError" data-testid="sh-events-error" class="p-3.5 rounded-xl bg-rose-50 dark:bg-rose-950/30 border border-rose-200 dark:border-rose-800 text-xs text-rose-800 dark:text-rose-200 flex items-center justify-between gap-2">
              <span>{{ eventsError.message }}</span>
              <button type="button" @click="fetchEvents()" class="font-bold underline shrink-0">Coba Lagi</button>
            </div>
            <template v-else-if="events">
              <div v-if="events.rejectedCount > 0" class="px-3 py-2 rounded-xl bg-amber-50 dark:bg-amber-950/30 border border-amber-200 dark:border-amber-800 text-[11px] text-amber-900 dark:text-amber-200">
                Data parsial: {{ events.rejectedCount }} entri kejadian tidak valid diabaikan.
              </div>
              <div class="border border-slate-200 dark:border-slate-800 rounded-xl overflow-x-auto">
                <table class="w-full min-w-[900px] text-left border-collapse text-[11px]">
                  <thead class="bg-slate-50 dark:bg-slate-800/70 text-slate-600 dark:text-slate-300 font-bold border-b border-slate-200 dark:border-slate-800">
                    <tr>
                      <th class="py-2.5 px-3">Prioritas &amp; Status</th>
                      <th class="py-2.5 px-3">Keterangan Insiden</th>
                      <th class="py-2.5 px-3">Mulai Gangguan</th>
                      <th class="py-2.5 px-3">Pertama Terdeteksi</th>
                      <th class="py-2.5 px-3">Deteksi / Respons</th>
                      <th class="py-2.5 px-3">PIC &amp; Tindakan Pertama</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-slate-100 dark:divide-slate-800 text-slate-700 dark:text-slate-300">
                    <tr v-if="events.items.length === 0">
                      <td colspan="6" class="py-8 text-center text-slate-500 dark:text-slate-400">
                        Tidak ada kejadian yang tercatat untuk filter ini.
                      </td>
                    </tr>
                    <tr v-for="ev in events.items" :key="ev.eventId" class="hover:bg-slate-50/70 dark:hover:bg-slate-800/30">
                      <td class="py-2.5 px-3 whitespace-nowrap space-y-1">
                        <div>
                          <span :class="['inline-flex px-1.5 py-0.5 rounded border text-[10px] font-bold', ev.priorityMeta.badgeClass]">{{ ev.priorityMeta.label }}</span>
                        </div>
                        <div>
                          <span :class="['inline-flex px-1.5 py-0.5 rounded border text-[10px] font-bold', ev.stateMeta.badgeClass]">{{ ev.stateLabel }}</span>
                        </div>
                      </td>
                      <td class="py-2.5 px-3 max-w-xs">
                        <div class="font-semibold text-slate-900 dark:text-white">{{ ev.reason }}</div>
                        <div v-if="ev.runbookRef" class="text-[10px] font-mono text-slate-500 mt-0.5">{{ ev.runbookRef }}</div>
                      </td>
                      <td class="py-2.5 px-3 whitespace-nowrap">{{ ev.incidentStartedText }}</td>
                      <td class="py-2.5 px-3 whitespace-nowrap">{{ ev.firstDetectedText }}</td>
                      <td class="py-2.5 px-3 whitespace-nowrap">
                        <div>Deteksi: {{ ev.detectionDelayText }}</div>
                        <div>Respons: {{ ev.officerResponseText }}</div>
                      </td>
                      <td class="py-2.5 px-3 max-w-xs">
                        <div class="font-semibold">{{ ev.pic }}</div>
                        <div class="text-slate-500 dark:text-slate-400">{{ ev.firstAction }}</div>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>

              <!-- Pagination -->
              <div class="flex flex-wrap items-center justify-between gap-2 text-xs text-slate-600 dark:text-slate-400">
                <span data-testid="sh-events-page-info">
                  Halaman {{ events.pagination.page }} dari {{ Math.max(1, events.pagination.totalPages) }} ({{ events.pagination.totalItems }} kejadian)
                </span>
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    data-testid="sh-events-prev"
                    :disabled="events.pagination.page <= 1"
                    @click="changeEventPage(events.pagination.page - 1)"
                    class="px-3 py-1.5 rounded-lg border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 font-bold disabled:opacity-40"
                  >
                    Sebelumnya
                  </button>
                  <button
                    type="button"
                    data-testid="sh-events-next"
                    :disabled="events.pagination.page >= events.pagination.totalPages"
                    @click="changeEventPage(events.pagination.page + 1)"
                    class="px-3 py-1.5 rounded-lg border border-slate-200 dark:border-slate-700 bg-white dark:bg-slate-800 font-bold disabled:opacity-40"
                  >
                    Berikutnya
                  </button>
                </div>
              </div>
            </template>
          </div>

          <!-- TAB 5: RILIS -->
          <div v-else-if="activeTab === 'rilis' && summary" class="space-y-4">
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Versi Aplikasi &amp; Konsistensi Rilis</div>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ releaseView.statusMeta.icon }}</span>
                  {{ releaseView.statusMeta.label }}
                </span>
                <div class="text-xs text-slate-700 dark:text-slate-300 mt-1">{{ releaseView.appVersionText }}</div>
                <div class="text-[11px] text-slate-500 dark:text-slate-400">Waktu pengukuran: {{ releaseView.measuredAtText }}</div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200 dark:border-slate-700 space-y-2">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Kesesuaian Running Digest</div>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.runningDigestMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ releaseView.runningDigestMeta.icon }}</span>
                  {{ releaseView.runningDigestLabel }}
                </span>
                <div v-if="releaseView.backupManifestVersionIgnored" class="text-[11px] text-slate-500 dark:text-slate-400">
                  Versi manifest backup diabaikan dan tidak dijadikan bukti versi aplikasi berjalan.
                </div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 space-y-1">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Active Release Pointer (Commit SHA)</div>
                <div class="font-mono text-xs text-slate-900 dark:text-white break-all">
                  {{ releaseView.activePointerSha || 'Belum diketahui' }}
                </div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800 space-y-1">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Release Manifest (Commit SHA)</div>
                <div class="font-mono text-xs text-slate-900 dark:text-white break-all">
                  {{ releaseView.releaseManifestSha || 'Belum diketahui' }}
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </template>
  </div>
</template>

<script setup>
import { computed, onBeforeUnmount, onMounted, ref, watch } from 'vue'
import { getActivePinia } from 'pinia'
import PageHeader from '../components/PageHeader.vue'
import systemHealthService from '../services/systemHealthService'
import { useAuthStore } from '../stores/authStore'
import { getStatusMeta } from '../utils/backupStatus'
import {
  EVENT_PRIORITY_FILTERS,
  EVENT_STATUS_FILTERS,
  SYSTEM_HEALTH_POLL_INTERVAL_MS,
  TREND_RANGES,
  buildReleaseView,
  buildServiceRows,
  buildSvgTrendSegments,
  isSystemHealthFeatureEnabled,
  mapSystemHealthApiError,
  normalizeEventsPayload,
  normalizeSummaryPayload,
  normalizeTrendsPayload,
} from '../utils/systemHealth'

const TABS = [
  { id: 'ringkasan', label: 'Ringkasan', icon: 'dashboard' },
  { id: 'layanan', label: 'Layanan', icon: 'dns' },
  { id: 'backup', label: 'Backup & DR', icon: 'storage' },
  { id: 'kejadian', label: 'Kejadian', icon: 'notifications_active' },
  { id: 'rilis', label: 'Rilis', icon: 'verified' },
]

const authStore = getActivePinia() ? useAuthStore() : null
const featureEnabled = computed(() => isSystemHealthFeatureEnabled())
const isAuthorizedAdmin = computed(() => {
  if (!authStore) return false
  return Boolean(authStore.isAuthenticated && authStore.isAdmin && authStore.token)
})

const activeTab = ref('ringkasan')
const selectedRange = ref('24h')
const eventStatusFilter = ref('ALL')
const eventPriorityFilter = ref('ALL')
const eventPage = ref(1)

const summary = ref(null)
const summaryError = ref(null)
const isSummaryLoading = ref(false)

const trends = ref(null)
const trendsError = ref(null)
const isTrendsLoading = ref(false)

const events = ref(null)
const eventsError = ref(null)
const isEventsLoading = ref(false)

const autoRefreshEnabled = ref(true)
const pollingStopped = ref(false)

let pollTimer = null
let summaryAbort = null
let trendsAbort = null
let eventsAbort = null
let summaryReqId = 0
let trendsReqId = 0
let eventsReqId = 0
let summaryInFlight = false
let sessionGen = 0

const sessionIdentity = () => (authStore ? `${authStore.user?.id ?? ''}:${authStore.user?.role ?? ''}` : '')
const isActiveContext = (expectedGen, expectedIdentity) =>
  expectedGen === sessionGen
  && featureEnabled.value
  && isAuthorizedAdmin.value
  && sessionIdentity() === expectedIdentity

const serviceView = computed(() => buildServiceRows(summary.value?.services ?? null))
const releaseView = computed(() => buildReleaseView(summary.value?.releaseIdentity ?? null, summary.value))
const trendChart = (seriesItem) => buildSvgTrendSegments(seriesItem.points)

const abortAllRequests = () => {
  if (summaryAbort) { summaryAbort.abort(); summaryAbort = null }
  if (trendsAbort) { trendsAbort.abort(); trendsAbort = null }
  if (eventsAbort) { eventsAbort.abort(); eventsAbort = null }
  summaryInFlight = false
}

const stopPolling = () => {
  if (pollTimer !== null) {
    clearInterval(pollTimer)
    pollTimer = null
  }
}

const clearAllState = () => {
  sessionGen += 1
  stopPolling()
  abortAllRequests()
  summary.value = null
  summaryError.value = null
  isSummaryLoading.value = false
  trends.value = null
  trendsError.value = null
  isTrendsLoading.value = false
  events.value = null
  eventsError.value = null
  isEventsLoading.value = false
}

const fetchSummary = async () => {
  if (!featureEnabled.value || !isAuthorizedAdmin.value || summaryInFlight) return
  if (summaryAbort) summaryAbort.abort()
  const controller = new AbortController()
  summaryAbort = controller
  const reqId = ++summaryReqId
  const gen = sessionGen
  const id = sessionIdentity()
  summaryInFlight = true
  isSummaryLoading.value = true

  try {
    const raw = await systemHealthService.getSummary({ signal: controller.signal })
    if (reqId !== summaryReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeSummaryPayload(raw)
    if (!parsed.ok) {
      summaryError.value = { code: 'INVALID_DATA', stopPolling: false, message: parsed.error }
      summary.value = null
    } else {
      summary.value = parsed.value
      summaryError.value = null
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== summaryReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    summaryError.value = mapped
    if (mapped.stopPolling) {
      pollingStopped.value = true
      stopPolling()
    }
  } finally {
    if (reqId === summaryReqId) {
      summaryInFlight = false
      isSummaryLoading.value = false
      if (summaryAbort === controller) summaryAbort = null
    }
  }
}

const fetchTrends = async () => {
  if (!featureEnabled.value || !isAuthorizedAdmin.value) return
  if (trendsAbort) trendsAbort.abort()
  const controller = new AbortController()
  trendsAbort = controller
  const reqId = ++trendsReqId
  const gen = sessionGen
  const id = sessionIdentity()
  isTrendsLoading.value = true

  try {
    const raw = await systemHealthService.getTrends(selectedRange.value, { signal: controller.signal })
    if (reqId !== trendsReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeTrendsPayload(raw)
    if (!parsed.ok) {
      trendsError.value = { code: 'INVALID_DATA', message: parsed.error }
      trends.value = null
    } else {
      trends.value = parsed.value
      trendsError.value = null
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== trendsReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    trendsError.value = mapped
    if (mapped.stopPolling) {
      pollingStopped.value = true
      stopPolling()
    }
  } finally {
    if (reqId === trendsReqId) {
      isTrendsLoading.value = false
      if (trendsAbort === controller) trendsAbort = null
    }
  }
}

const fetchEvents = async () => {
  if (!featureEnabled.value || !isAuthorizedAdmin.value) return
  if (eventsAbort) eventsAbort.abort()
  const controller = new AbortController()
  eventsAbort = controller
  const reqId = ++eventsReqId
  const gen = sessionGen
  const id = sessionIdentity()
  isEventsLoading.value = true

  try {
    const raw = await systemHealthService.getEvents(
      {
        page: eventPage.value,
        limit: 20,
        status: eventStatusFilter.value,
        priority: eventPriorityFilter.value !== 'ALL' ? eventPriorityFilter.value : undefined,
      },
      { signal: controller.signal },
    )
    if (reqId !== eventsReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeEventsPayload(raw)
    if (!parsed.ok) {
      eventsError.value = { code: 'INVALID_DATA', message: parsed.error }
      events.value = null
    } else {
      events.value = parsed.value
      eventsError.value = null
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== eventsReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    eventsError.value = mapped
    if (mapped.stopPolling) {
      pollingStopped.value = true
      stopPolling()
    }
  } finally {
    if (reqId === eventsReqId) {
      isEventsLoading.value = false
      if (eventsAbort === controller) eventsAbort = null
    }
  }
}

const refreshAll = async () => {
  if (!featureEnabled.value || !isAuthorizedAdmin.value) return
  await fetchSummary()
  if (pollingStopped.value) return
  if (activeTab.value === 'ringkasan') {
    await fetchTrends()
  } else if (activeTab.value === 'kejadian') {
    await fetchEvents()
  }
}

const startPollingIfAllowed = () => {
  stopPolling()
  if (
    !autoRefreshEnabled.value
    || pollingStopped.value
    || !featureEnabled.value
    || !isAuthorizedAdmin.value
    || (typeof document !== 'undefined' && document.hidden)
  ) {
    return
  }
  pollTimer = setInterval(() => {
    if (typeof document !== 'undefined' && document.hidden) {
      stopPolling()
      return
    }
    fetchSummary()
  }, SYSTEM_HEALTH_POLL_INTERVAL_MS)
}

const toggleAutoRefresh = () => {
  autoRefreshEnabled.value = !autoRefreshEnabled.value
  if (autoRefreshEnabled.value) {
    pollingStopped.value = false
    startPollingIfAllowed()
  } else {
    stopPolling()
  }
}

const switchTab = (tabId) => {
  activeTab.value = tabId
  if (tabId === 'ringkasan' && !trends.value && !isTrendsLoading.value) {
    fetchTrends()
  } else if (tabId === 'kejadian' && !events.value && !isEventsLoading.value) {
    fetchEvents()
  }
}

const selectTrendRange = (range) => {
  selectedRange.value = range
  fetchTrends()
}

const onEventFilterChange = () => {
  eventPage.value = 1
  fetchEvents()
}

const changeEventPage = (nextPage) => {
  if (nextPage < 1) return
  eventPage.value = nextPage
  fetchEvents()
}

const handleVisibilityChange = () => {
  if (typeof document === 'undefined') return
  if (document.hidden) {
    stopPolling()
  } else {
    startPollingIfAllowed()
  }
}

if (authStore) {
  watch(
    () => [authStore.isAuthenticated, authStore.token, authStore.user?.id, authStore.user?.role],
    ([isAuth, token, userId, role], prev) => {
      const changedIdentityOrRole = prev && (userId !== prev[2] || role !== prev[3])
      if (!isAuth || !token || role !== 'ADMIN' || changedIdentityOrRole) {
        pollingStopped.value = true
        clearAllState()
      }
    },
  )
}

onMounted(() => {
  if (typeof document !== 'undefined') {
    document.addEventListener('visibilitychange', handleVisibilityChange)
  }
  if (featureEnabled.value && isAuthorizedAdmin.value) {
    refreshAll().then(() => startPollingIfAllowed())
  }
})

onBeforeUnmount(() => {
  if (typeof document !== 'undefined') {
    document.removeEventListener('visibilitychange', handleVisibilityChange)
  }
  clearAllState()
})
</script>
