<template>
  <div class="space-y-5 pb-10 min-w-0">
    <PageHeader title="Kesehatan Sistem" subtitle="Pemantauan Operasional Baca-Saja (ADMIN)" />

    <!-- Feature Flag Disabled State -->
    <div
      v-if="!featureEnabled"
      data-testid="sh-feature-disabled"
      class="p-6 rounded-2xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 shadow-sm flex items-start gap-3"
    >
      <span class="material-icons text-2xl text-slate-500 dark:text-slate-400 shrink-0">visibility_off</span>
      <div class="space-y-1">
        <h2 class="text-sm font-bold text-slate-900 dark:text-white">Fitur Kesehatan Sistem Belum Diaktifkan</h2>
        <p class="text-xs text-slate-600 dark:text-slate-300">
          Dashboard pemantauan sedang nonaktif secara default pada aplikasi ini. Tidak ada permintaan data yang dikirim ke server.
        </p>
      </div>
    </div>

    <!-- Non-ADMIN Access Denied State -->
    <div
      v-else-if="!isAuthorizedAdmin"
      data-testid="sh-access-denied"
      class="p-6 rounded-2xl bg-rose-50 dark:bg-rose-950 border border-rose-200 dark:border-rose-700 flex items-start gap-3"
    >
      <span class="material-icons text-2xl text-rose-600 dark:text-rose-300 shrink-0">block</span>
      <div class="space-y-1">
        <h2 class="text-sm font-bold text-rose-900 dark:text-rose-50">Akses Khusus Administrator</h2>
        <p class="text-xs text-rose-800 dark:text-rose-200">
          Halaman Kesehatan Sistem hanya dapat diakses oleh pengguna dengan peran ADMIN yang sedang masuk.
        </p>
      </div>
    </div>

    <!-- Main Read-Only Dashboard -->
    <template v-else>
      <!-- Control Toolbar -->
      <div class="flex flex-col sm:flex-row sm:items-center justify-between gap-3 p-3.5 sm:p-4 rounded-2xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 shadow-sm">
        <div class="flex flex-wrap items-center gap-x-4 gap-y-1.5 text-[11px] text-slate-600 dark:text-slate-300">
          <span class="inline-flex items-center gap-1.5 font-semibold text-slate-800 dark:text-slate-100 tabular-nums">
            <span class="material-icons text-sm text-[#4A8BDF]">schedule</span>
            Pembaruan ringkasan: <span data-testid="sh-last-updated">{{ summaryFetchedAtText || summary?.generatedAtText || 'Belum dimuat' }}</span>
          </span>
          <span
            v-if="activeTab === 'ringkasan' && trendsFetchedAtText && trendsFetchedAtText !== summaryFetchedAtText"
            data-testid="sh-trends-updated"
            class="inline-flex items-center gap-1 text-[10px] text-slate-600 dark:text-slate-300 tabular-nums"
          >
            Tren: {{ trendsFetchedAtText }}
          </span>
          <span
            v-if="activeTab === 'kejadian' && eventsFetchedAtText && eventsFetchedAtText !== summaryFetchedAtText"
            data-testid="sh-events-updated"
            class="inline-flex items-center gap-1 text-[10px] text-slate-600 dark:text-slate-300 tabular-nums"
          >
            Kejadian: {{ eventsFetchedAtText }}
          </span>
          <span class="inline-flex items-center gap-1 px-2 py-0.5 rounded-md bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 font-bold text-[10px] border border-slate-200 dark:border-slate-600">
            <span class="material-icons text-xs">lock</span>
            Mode Baca-Saja
          </span>
          <span v-if="autoRefreshEnabled && !pollingStopped && !accessRevoked" class="text-[10px] text-slate-500 dark:text-slate-400">
            Auto-refresh 60 detik (jeda otomatis saat tab tidak aktif)
          </span>
          <span v-else-if="accessRevoked || pollingStopped" class="text-[10px] font-semibold text-amber-800 dark:text-amber-300">
            Auto-refresh dihentikan
          </span>
        </div>

        <div class="flex flex-wrap items-center gap-2 shrink-0">
          <button
            type="button"
            data-testid="sh-toggle-polling"
            :disabled="accessRevoked"
            @click="toggleAutoRefresh"
            class="px-3 py-1.5 rounded-xl border text-[11px] font-bold transition-colors flex items-center gap-1 disabled:opacity-40 disabled:cursor-not-allowed"
            :class="autoRefreshEnabled && !pollingStopped && !accessRevoked
              ? 'bg-emerald-50 border-emerald-200 text-emerald-800 dark:bg-emerald-950 dark:border-emerald-700 dark:text-emerald-200'
              : 'bg-slate-50 border-slate-200 text-slate-700 dark:bg-slate-800 dark:border-slate-600 dark:text-slate-200'"
          >
            <span class="material-icons text-sm">{{ autoRefreshEnabled && !pollingStopped && !accessRevoked ? 'sync' : 'sync_disabled' }}</span>
            {{ autoRefreshEnabled && !pollingStopped && !accessRevoked ? 'Auto ON' : 'Auto OFF' }}
          </button>
          <button
            type="button"
            data-testid="sh-manual-refresh"
            :disabled="isSummaryLoading || accessRevoked || retryAfterRemainingSec > 0"
            @click="refreshAll"
            class="px-3.5 py-1.5 rounded-xl bg-[#4A8BDF] hover:bg-[#3A6ABF] text-white text-[11px] font-bold transition-colors flex items-center gap-1.5 disabled:opacity-40 disabled:cursor-not-allowed"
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
        class="p-4 rounded-2xl border border-rose-200 dark:border-rose-700 bg-rose-50 dark:bg-rose-950 text-rose-900 dark:text-rose-50 flex flex-col sm:flex-row sm:items-center justify-between gap-3"
      >
        <div class="flex items-start gap-2.5">
          <span class="material-icons text-xl text-rose-600 dark:text-rose-300 shrink-0 mt-0.5">error_outline</span>
          <div class="text-xs">
            <div class="font-bold">{{ summary ? 'Gagal Memperbarui Data Kesehatan Sistem' : 'Gagal Memuat Ringkasan Kesehatan Sistem' }}</div>
            <p class="mt-0.5">{{ summaryError.message }}</p>
          </div>
        </div>
        <button
          v-if="!summaryError.revokeAccess && !accessRevoked"
          type="button"
          data-testid="sh-retry-btn"
          :disabled="retryAfterRemainingSec > 0"
          @click="refreshAll"
          class="px-3.5 py-2 rounded-xl bg-rose-600 hover:bg-rose-500 text-white text-xs font-bold shrink-0 disabled:opacity-40 disabled:cursor-not-allowed"
        >
          {{ retryAfterRemainingSec > 0 ? `Tunggu ${retryAfterRemainingSec} dtk` : 'Coba Lagi' }}
        </button>
      </div>

      <!-- Active Retry-After Backoff Banner -->
      <div
        v-if="retryAfterRemainingSec > 0 && !accessRevoked"
        role="status"
        data-testid="sh-retry-after-banner"
        class="px-4 py-3 rounded-2xl border border-amber-300 dark:border-amber-600 bg-amber-50 dark:bg-amber-950 text-amber-950 dark:text-amber-50 flex items-start gap-2.5 text-xs"
      >
        <span class="material-icons text-lg text-amber-600 dark:text-amber-300 shrink-0 mt-0.5">hourglass_top</span>
        <div>
          <span class="font-bold">Masa Tunggu Server Aktif (HTTP 429):</span>
          Tunggu <strong class="tabular-nums">{{ retryAfterRemainingSec }} detik</strong> sebelum mengirim permintaan pemantauan berikutnya. Tidak ada request otomatis tambahan yang dikirim selama masa tunggu ini.
        </div>
      </div>

      <!-- Stale Data Notice (Shown when preserving previous valid summary after timeout / network / 429) -->
      <div
        v-if="summary && summaryStaleDueToError"
        role="status"
        data-testid="sh-stale-warning"
        class="px-4 py-3 rounded-2xl border border-orange-300 dark:border-orange-600 bg-orange-50 dark:bg-orange-950 text-orange-950 dark:text-orange-50 flex items-start gap-2.5 text-xs"
      >
        <span class="material-icons text-lg text-orange-600 dark:text-orange-300 shrink-0 mt-0.5">history_toggle_off</span>
        <div>
          <span class="font-bold">Data Belum Diperbarui:</span>
          Menampilkan hasil pengambilan terakhir yang sah pada <strong class="tabular-nums">{{ summaryFetchedAtText || summary.generatedAtText }}</strong>.
          Status sebelumnya: <strong>{{ summary.overallMeta.label }} ({{ summary.overallMeta.code }})</strong>. Jangan anggap data lama ini sebagai kondisi aktual saat ini.
        </div>
      </div>

      <!-- Top Operational Impact & Status Strip -->
      <div
        v-if="summary"
        data-testid="sh-overall-banner"
        :class="['p-4 sm:p-5 rounded-2xl border shadow-sm space-y-3', effectiveBannerMeta.bannerClass]"
      >
        <div class="flex flex-col lg:flex-row lg:items-center justify-between gap-3">
          <div class="flex items-start gap-3 min-w-0">
            <span class="material-icons text-2xl sm:text-3xl shrink-0 mt-0.5" :class="effectiveBannerMeta.iconClass">
              {{ effectiveBannerMeta.icon }}
            </span>
            <div class="min-w-0">
              <div class="flex flex-wrap items-center gap-2">
                <span class="text-xs font-black uppercase tracking-wider">Status Kesehatan Keseluruhan</span>
                <span
                  data-testid="sh-overall-badge"
                  :class="['px-2.5 py-0.5 rounded-md text-[11px] font-bold inline-flex items-center gap-1', effectiveBannerMeta.solidBadgeClass]"
                >
                  {{ effectiveBannerMeta.label }} ({{ effectiveBannerMeta.code }})
                </span>
                <span
                  data-testid="sh-dq-badge"
                  :class="['px-2 py-0.5 rounded-md border text-[10px] font-bold inline-flex items-center gap-1', summary.dataQuality.meta.badgeClass]"
                >
                  Kualitas Data: {{ summary.dataQuality.meta.label }} ({{ summary.dataQuality.overall }})
                </span>
                <span
                  v-if="summaryStaleDueToError"
                  class="px-2 py-0.5 rounded-md border text-[10px] font-bold bg-orange-100 text-orange-900 border-orange-300 dark:bg-orange-900 dark:text-orange-100 dark:border-orange-600"
                >
                  Data Lama (Belum Diperbarui)
                </span>
              </div>
              <p class="text-xs mt-1 font-medium leading-relaxed">{{ effectiveBannerReason }}</p>
            </div>
          </div>
        </div>

        <!-- Top Impact Summary -->
        <div
          v-if="summary.topImpact"
          data-testid="sh-top-impact"
          class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 grid grid-cols-1 md:grid-cols-2 lg:grid-cols-4 gap-3 text-xs text-slate-800 dark:text-slate-100"
        >
          <div class="lg:col-span-2 min-w-0">
            <div class="flex flex-wrap items-center gap-1.5 mb-1">
              <span class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Masalah Paling Berdampak</span>
              <span :class="['px-1.5 py-0.5 rounded border text-[10px] font-bold', summary.topImpact.priority.badgeClass]">
                {{ summary.topImpact.priority.label }}
              </span>
            </div>
            <div class="font-bold">{{ summary.topImpact.summary }}</div>
            <div class="text-[11px] text-slate-600 dark:text-slate-300 mt-0.5 tabular-nums">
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
            <div class="text-[11px] leading-relaxed">{{ summary.topImpact.firstAction }}</div>
          </div>
        </div>
      </div>

      <!-- Navigation Tabs (5 Tabs) -->
      <div class="bg-white dark:bg-slate-900 rounded-2xl border border-slate-200 dark:border-slate-700 shadow-sm overflow-hidden">
        <div
          role="tablist"
          aria-label="Navigasi tab Kesehatan Sistem"
          class="flex border-b border-slate-200 dark:border-slate-700 px-2 sm:px-4 pt-2 gap-1 sm:gap-2 overflow-x-auto bg-slate-50 dark:bg-slate-800"
        >
          <button
            v-for="tab in TABS"
            :key="tab.id"
            role="tab"
            type="button"
            :aria-selected="activeTab === tab.id"
            :data-testid="'sh-tab-' + tab.id"
            @click="switchTab(tab.id)"
            :class="[
              'px-2.5 sm:px-4 py-2.5 text-[11px] sm:text-xs font-bold border-b-2 transition-colors flex items-center gap-1.5 whitespace-nowrap shrink-0',
              activeTab === tab.id
                ? 'border-[#4A8BDF] text-[#2F5DA8] dark:text-[#7BB4F0]'
                : 'border-transparent text-slate-600 hover:text-slate-900 dark:text-slate-300 dark:hover:text-white'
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
            <!-- Data quality or source warning -->
            <div
              v-if="summary.dataQuality.overall !== 'HEALTHY' || summary.sourceMeta?.isDegraded"
              data-testid="sh-summary-dq-warning"
              class="px-3.5 py-2.5 rounded-xl border text-xs flex items-start gap-2"
              :class="summary.dataQuality.overall === 'STALE'
                ? 'bg-orange-50 dark:bg-orange-950 border-orange-300 dark:border-orange-700 text-orange-950 dark:text-orange-100'
                : 'bg-amber-50 dark:bg-amber-950 border-amber-300 dark:border-amber-700 text-amber-950 dark:text-amber-100'"
            >
              <span class="material-icons text-base shrink-0 mt-0.5">{{ summary.dataQuality.meta.icon }}</span>
              <span>{{ summary.dataQuality.warningText || summary.sourceMeta?.message || 'Kualitas data monitoring perlu ditinjau.' }}</span>
            </div>

            <!-- 3 Summary Dimension Cards -->
            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 flex flex-col gap-1.5">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Layanan Aktif</div>
                <div class="flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', serviceView.statusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ serviceView.statusMeta.icon }}</span>
                    {{ serviceView.statusMeta.label }}
                  </span>
                </div>
                <div class="text-xs text-slate-800 dark:text-slate-100 font-semibold mt-1">{{ serviceView.coreSummaryText }}</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">P95 API: {{ serviceView.latency.valueText }}</div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 flex flex-col gap-1.5">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Perlindungan Data</div>
                <div class="flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.overallMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ summary.backupView.overallMeta.icon }}</span>
                    {{ summary.backupView.overallMeta.label }}
                  </span>
                </div>
                <div class="text-xs text-slate-800 dark:text-slate-100 font-semibold mt-1">
                  Auto sah: {{ summary.backupView.automaticBackup.age.text }}
                </div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">
                  Lokal sah: {{ summary.backupView.localRecoveryPoint.age.text }} ({{ summary.backupView.localRecoveryPoint.backupTypeLabel }})
                </div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 flex flex-col gap-1.5">
                <div class="text-[11px] font-bold uppercase text-slate-500 dark:text-slate-400">Ringkasan Versi Aplikasi</div>
                <div class="flex items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.statusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ releaseView.statusMeta.icon }}</span>
                    {{ releaseView.statusMeta.label }}
                  </span>
                </div>
                <div class="text-[11px] font-mono text-slate-800 dark:text-slate-100 mt-1 truncate">
                  Pointer: {{ releaseView.activePointerSha ? releaseView.activePointerSha.slice(0, 12) : 'Belum diketahui' }}
                </div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">
                  Digest berjalan: {{ releaseView.runningDigestLabel }}
                </div>
              </div>
            </div>

            <!-- Trend Chart Panel -->
            <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 space-y-3">
              <div class="flex flex-col md:flex-row md:items-center justify-between gap-2.5">
                <div>
                  <h3 class="text-xs font-bold uppercase tracking-wider text-slate-900 dark:text-white flex items-center gap-1.5">
                    <span class="material-icons text-sm text-[#4A8BDF]">show_chart</span>
                    Grafik Tren Operasional
                  </h3>
                  <p class="text-[11px] text-slate-600 dark:text-slate-300">
                    Trafik probe dipisahkan. Interval tanpa trafik ditampilkan kosong (tidak diinterpolasi).
                    <span v-if="trendsFetchedAtText" class="ml-1 tabular-nums">· Diambil: {{ trendsFetchedAtText }}</span>
                  </p>
                </div>
                <div class="flex flex-wrap sm:flex-nowrap gap-1.5 shrink-0">
                  <button
                    v-for="r in TREND_RANGES"
                    :key="r.value"
                    type="button"
                    :data-testid="'sh-range-' + r.value"
                    :disabled="accessRevoked"
                    @click="selectTrendRange(r.value)"
                    :class="[
                      'px-2.5 py-1 rounded-lg text-[11px] font-bold border transition-colors whitespace-nowrap disabled:opacity-40',
                      selectedRange === r.value
                        ? 'bg-[#4A8BDF] text-white border-[#4A8BDF]'
                        : 'bg-slate-50 dark:bg-slate-800 text-slate-700 dark:text-slate-200 border-slate-200 dark:border-slate-600 hover:bg-slate-100 dark:hover:bg-slate-700'
                    ]"
                  >
                    {{ r.label }}
                  </button>
                </div>
              </div>

              <!-- Trends Fetch Error -->
              <div v-if="trendsError" data-testid="sh-trends-error" class="p-3 rounded-xl bg-rose-50 dark:bg-rose-950 border border-rose-200 dark:border-rose-700 text-xs text-rose-900 dark:text-rose-100 flex items-center justify-between gap-2">
                <span>{{ trendsStaleDueToError ? 'Gagal memperbarui grafik (menampilkan data lama): ' : '' }}{{ trendsError.message }}</span>
                <button v-if="!trendsError.revokeAccess && !accessRevoked" type="button" data-testid="sh-trends-retry" :disabled="retryAfterRemainingSec > 0" @click="fetchTrends()" class="font-bold underline shrink-0 disabled:opacity-40 disabled:no-underline disabled:cursor-not-allowed">{{ retryAfterRemainingSec > 0 ? `Tunggu ${retryAfterRemainingSec} dtk` : 'Coba Lagi' }}</button>
              </div>

              <!-- Trends Source State Warning (HTTP 200 with meta.sourceState != OK) -->
              <div
                v-if="trends && trends.sourceMeta?.isDegraded"
                data-testid="sh-trends-source-warning"
                class="p-3 rounded-xl bg-amber-50 dark:bg-amber-950 border border-amber-300 dark:border-amber-700 text-xs text-amber-950 dark:text-amber-100 flex flex-col sm:flex-row sm:items-center justify-between gap-2"
              >
                <div class="flex items-start gap-2">
                  <span class="material-icons text-base text-amber-700 dark:text-amber-300 shrink-0 mt-0.5">warning</span>
                  <span>
                    <strong>Sumber Data Grafik Bermasalah ({{ trends.sourceMeta.label }}):</strong>
                    {{ trends.sourceMeta.message }}
                    <template v-if="trends.series.length > 0"> Menampilkan sebagian data yang berhasil dibaca.</template>
                  </span>
                </div>
                <button v-if="!accessRevoked" type="button" data-testid="sh-trends-source-retry" :disabled="retryAfterRemainingSec > 0" @click="fetchTrends()" class="font-bold underline shrink-0 disabled:opacity-40 disabled:no-underline disabled:cursor-not-allowed">{{ retryAfterRemainingSec > 0 ? `Tunggu ${retryAfterRemainingSec} dtk` : 'Coba Lagi' }}</button>
              </div>

              <!-- Trends Partial Invalid Data Warning -->
              <div
                v-if="trends && trends.sourceMeta?.isHealthy && (trends.invalidSeriesCount > 0 || trends.invalidPointCount > 0)"
                class="px-3 py-2 rounded-xl bg-amber-50 dark:bg-amber-950 border border-amber-300 dark:border-amber-700 text-[11px] text-amber-950 dark:text-amber-100"
              >
                Data grafik bersifat parsial: {{ trends.invalidSeriesCount }} seri dan {{ trends.invalidPointCount }} titik data tidak valid diabaikan.
              </div>

              <div v-if="isTrendsLoading && !trends" class="py-8 text-center text-xs text-slate-500 dark:text-slate-400">
                Memuat data tren...
              </div>
              <div
                v-else-if="!trendsError && (!trends || trends.series.length === 0)"
                data-testid="sh-trends-empty"
                class="py-8 text-center text-xs text-slate-600 dark:text-slate-300 bg-slate-50 dark:bg-slate-800 rounded-xl border border-dashed border-slate-300 dark:border-slate-600 px-4"
              >
                <template v-if="trends && trends.sourceMeta?.isDegraded">
                  Sumber data grafik tidak tersedia ({{ trends.sourceMeta.label }}). Kondisi ini bukan berarti riwayat grafik kosong.
                </template>
                <template v-else-if="trends && trends.invalidSeriesCount > 0">
                  Seluruh data seri grafik yang diterima tidak valid sehingga tidak dapat ditampilkan.
                </template>
                <template v-else>
                  Riwayat grafik belum tersedia untuk rentang ini. Tidak ada data fiktif yang dibuat.
                </template>
              </div>
              <div v-else-if="trends && trends.series.length > 0" class="grid grid-cols-1 lg:grid-cols-2 gap-4">
                <div
                  v-for="s in trends.series"
                  :key="s.logicalId"
                  class="p-3.5 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2"
                >
                  <div class="flex items-center justify-between gap-2">
                    <span class="text-xs font-bold text-slate-900 dark:text-white">{{ s.label }}</span>
                    <span class="text-[10px] font-mono text-slate-500 dark:text-slate-400">{{ s.unit }}</span>
                  </div>
                  <template v-if="trendChart(s).hasNumericData">
                    <svg viewBox="0 0 600 140" class="w-full h-32 text-[#4A8BDF] dark:text-[#7BB4F0]" role="img" :aria-label="'Grafik tren ' + s.label">
                      <line x1="16" y1="124" x2="584" y2="124" stroke="currentColor" stroke-opacity="0.2" stroke-width="1" />
                      <line x1="16" y1="16" x2="584" y2="16" stroke="currentColor" stroke-opacity="0.2" stroke-width="1" stroke-dasharray="4 4" />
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
                        r="3.5"
                        fill="currentColor"
                      >
                        <title>{{ dot.labelWib }}: {{ dot.value }} {{ s.unit }}</title>
                      </circle>
                    </svg>
                    <div class="flex flex-wrap items-center justify-between gap-1 text-[10px] text-slate-600 dark:text-slate-300 tabular-nums">
                      <span>Mulai: {{ s.points[0]?.labelWib || '-' }}</span>
                      <span>Min: <strong>{{ trendChart(s).minVal }}</strong> · Maks: <strong>{{ trendChart(s).maxVal }}</strong> {{ s.unit }}</span>
                      <span>Akhir: {{ s.points[s.points.length - 1]?.labelWib || '-' }}</span>
                    </div>
                  </template>
                  <div v-else data-testid="sh-trends-no-traffic" class="py-6 text-center text-[11px] text-slate-600 dark:text-slate-300 bg-white dark:bg-slate-900 rounded-lg border border-dashed border-slate-200 dark:border-slate-700 px-3">
                    Tidak ada trafik bisnis pada interval ini (nilai tidak diisi angka fiktif).
                  </div>
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 2: LAYANAN -->
          <div v-else-if="activeTab === 'layanan' && summary" class="space-y-5">
            <div class="flex flex-wrap items-center justify-between gap-2 p-3.5 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
              <div class="flex items-center gap-2">
                <span :class="['inline-flex items-center gap-1 px-2.5 py-0.5 rounded-md border text-[11px] font-bold', serviceView.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ serviceView.statusMeta.icon }}</span>
                  {{ serviceView.statusMeta.label }}
                </span>
                <span class="text-xs font-bold text-slate-800 dark:text-slate-100">{{ serviceView.coreSummaryText }}</span>
              </div>
              <span class="text-[11px] text-slate-600 dark:text-slate-300">
                Tidak membaca status langsung dari Docker.
              </span>
            </div>

            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-4">
              <div
                v-for="svc in serviceView.coreRows"
                :key="svc.name"
                class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700"
              >
                <div class="text-xs font-bold text-slate-900 dark:text-white">{{ svc.name }}</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', svc.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ svc.statusMeta.icon }}</span>
                  {{ svc.statusMeta.label }}
                </span>
                <p class="text-[11px] text-slate-600 dark:text-slate-300 mt-1.5 leading-relaxed">{{ svc.detail }}</p>
              </div>
            </div>

            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <!-- Migrator -->
              <div data-testid="sh-migrator-card" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-200">Migrator (Tugas Satu Kali)</h4>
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
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-200">Upload Readiness</h4>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', serviceView.uploadReadiness.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ serviceView.uploadReadiness.statusMeta.icon }}</span>
                  {{ serviceView.uploadReadiness.statusMeta.label }}
                </span>
                <div class="text-[11px] text-slate-700 dark:text-slate-300 space-y-0.5 tabular-nums">
                  <div>Status tulis: <strong>{{ serviceView.uploadReadiness.writableText }}</strong></div>
                  <div>Diukur: {{ serviceView.uploadReadiness.measuredAtText }}</div>
                  <div>Berlaku hingga: {{ serviceView.uploadReadiness.validUntilText }}</div>
                </div>
              </div>

              <!-- API Latency P95 -->
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2">
                <h4 class="text-xs font-bold uppercase text-slate-700 dark:text-slate-200">Performa &amp; P95 API</h4>
                <div class="text-base font-black text-slate-900 dark:text-white tabular-nums">{{ serviceView.latency.valueText }}</div>
                <div class="text-[11px] text-slate-700 dark:text-slate-300 space-y-0.5 tabular-nums">
                  <div>Permintaan bisnis: {{ serviceView.latency.businessRequestCountText }}</div>
                  <div>Permintaan probe (terpisah): {{ serviceView.latency.probeRequestCountText }}</div>
                  <div v-if="serviceView.latency.sampleNote" class="text-[10px] text-slate-500 dark:text-slate-400">{{ serviceView.latency.sampleNote }}</div>
                </div>
              </div>
            </div>

            <!-- External Probe & Storage Summary (Separate from Internal Services) -->
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <div data-testid="sh-external-probe-card" class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 space-y-1.5">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Akses Eksternal Independen</div>
                <div class="flex flex-wrap items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', (summary.externalProbe?.statusMeta || getStatusMeta('UNKNOWN')).badgeClass]">
                    <span class="material-icons text-xs">{{ (summary.externalProbe?.statusMeta || getStatusMeta('UNKNOWN')).icon }}</span>
                    {{ (summary.externalProbe?.statusMeta || getStatusMeta('UNKNOWN')).label }}
                  </span>
                  <span v-if="summary.externalProbe?.httpStatus !== null && summary.externalProbe?.httpStatus !== undefined" class="text-[11px] font-mono text-slate-600 dark:text-slate-300">
                    HTTP {{ summary.externalProbe.httpStatus }}
                  </span>
                  <span v-if="summary.externalProbe?.latencyMs !== null && summary.externalProbe?.latencyMs !== undefined" class="text-[11px] text-slate-600 dark:text-slate-300 tabular-nums">
                    {{ summary.externalProbe.latencyMs }} ms
                  </span>
                </div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">{{ summary.externalProbe?.reason || 'Titik pengamatan eksternal independen belum dikonfigurasi.' }}</div>
                <div v-if="summary.externalProbe" class="text-[10px] text-slate-500 dark:text-slate-400 tabular-nums">
                  Perspektif: {{ summary.externalProbe.observerPerspective }} · Diukur: {{ summary.externalProbe.measuredAtText }}
                </div>
              </div>

              <div data-testid="sh-storage-card" class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 space-y-1.5">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Kapasitas Penyimpanan Host</div>
                <div class="text-base font-black text-slate-900 dark:text-white tabular-nums">
                  {{ summary.storage?.status === 'KNOWN' && summary.storage.freePercent !== null ? summary.storage.freePercent + '% kosong' : 'Belum diketahui' }}
                </div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">
                  {{ summary.storage?.status === 'KNOWN' ? 'Bukti kapasitas diterima dari host collector (tanpa jalur internal).' : 'Kapasitas penyimpanan belum tersedia dari sumber collector.' }}
                </div>
              </div>
            </div>
          </div>

          <!-- TAB 3: BACKUP & DR (Read-Only, Reuses backupStatus.js) -->
          <div v-else-if="activeTab === 'backup' && summary" class="space-y-4">
            <div class="flex flex-wrap items-center justify-between gap-2 px-3.5 py-2.5 rounded-xl border text-xs" :class="backupBannerClass">
              <div class="flex items-center gap-2 font-bold">
                <span class="material-icons text-base">{{ summary.backupView.overallMeta.icon }}</span>
                <span>Status Perlindungan Data: {{ summary.backupView.overallMeta.label }} ({{ summary.backupView.overallMeta.code }})</span>
              </div>
              <span class="text-[11px] font-semibold">Mode baca-saja · Tanpa restore otomatis</span>
            </div>

            <!-- Historical Host Evidence Notice -->
            <div
              v-if="summary.backupView.isHistoricalHostEvidence"
              data-testid="sh-backup-historical-notice"
              class="px-3.5 py-2.5 rounded-xl border border-orange-300 dark:border-orange-700 bg-orange-50 dark:bg-orange-950 text-orange-950 dark:text-orange-100 text-xs flex items-start gap-2"
            >
              <span class="material-icons text-base text-orange-600 dark:text-orange-300 shrink-0 mt-0.5">history_toggle_off</span>
              <div>
                <strong>Bukti Host Bersifat Historis ({{ summary.backupView.overallMeta.label }}):</strong>
                {{ summary.backupView.overallReason }}
              </div>
            </div>

            <!-- Active Failure Banner (Auto or Manual) -->
            <div
              v-if="summary.backupView.activeFailure?.visible"
              data-testid="sh-backup-active-failure"
              class="px-3.5 py-2.5 rounded-xl border border-rose-300 dark:border-rose-700 bg-rose-50 dark:bg-rose-950 text-rose-950 dark:text-rose-100 text-xs flex items-start gap-2"
            >
              <span class="material-icons text-base text-rose-600 dark:text-rose-300 shrink-0 mt-0.5">cancel</span>
              <div>
                <strong>Kegagalan Aktif ({{ summary.backupView.activeFailure.backupTypeLabel }}):</strong>
                {{ summary.backupView.activeFailure.reason }}
                <span class="tabular-nums ml-1">({{ summary.backupView.activeFailure.timestamp }})</span>
              </div>
            </div>

            <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-3 gap-4">
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Target RPO Resmi</div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1">{{ summary.backupView.targetRpoHours }} Jam</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300">Target interval 6 jam</div>
              </div>

              <!-- Auto Valid Last Point (ageMs strictly paired with latestValidAtUtc!) -->
              <div data-testid="sh-backup-auto-valid-card" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                <div class="flex items-center justify-between gap-1">
                  <span class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Backup Otomatis Sah Terakhir</span>
                  <span v-if="summary.backupView.automaticBackup.isOverdue" class="px-1.5 py-0.5 rounded border text-[10px] font-bold bg-amber-100 text-amber-900 border-amber-300 dark:bg-amber-950 dark:text-amber-200 dark:border-amber-700">
                    Terlambat
                  </span>
                </div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1 tabular-nums">{{ summary.backupView.automaticBackup.age.text }}</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300 tabular-nums">{{ summary.backupView.automaticBackup.timestamp }}</div>
                <div v-if="summary.backupView.automaticBackup.overdueText" class="text-[11px] font-semibold text-amber-800 dark:text-amber-300 mt-0.5">
                  Keterlambatan otomatis: {{ summary.backupView.automaticBackup.overdueText }}
                </div>
              </div>

              <!-- Auto Attempt (latestAttemptAtUtc strictly separate from valid backup!) -->
              <div data-testid="sh-backup-auto-attempt-card" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Percobaan Backup Otomatis Terakhir</div>
                <div class="text-sm font-bold text-slate-900 dark:text-white mt-1 tabular-nums">{{ summary.backupView.automaticBackup.latestAttemptAt }}</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(summary.backupView.automaticBackup.latestAttemptStatus).badgeClass]">
                  <span class="material-icons text-xs">{{ getStatusMeta(summary.backupView.automaticBackup.latestAttemptStatus).icon }}</span>
                  {{ getStatusMeta(summary.backupView.automaticBackup.latestAttemptStatus).label }}
                </span>
              </div>

              <!-- Manual Attempt -->
              <div data-testid="sh-backup-manual-attempt-card" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Percobaan Backup Manual Terakhir</div>
                <div class="text-sm font-bold text-slate-900 dark:text-white mt-1 tabular-nums">{{ summary.backupView.latestManualAttempt.timestamp }}</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(summary.backupView.latestManualAttempt.status).badgeClass]">
                  <span class="material-icons text-xs">{{ getStatusMeta(summary.backupView.latestManualAttempt.status).icon }}</span>
                  {{ getStatusMeta(summary.backupView.latestManualAttempt.status).label }}
                </span>
              </div>

              <!-- Local Recovery Point -->
              <div data-testid="sh-backup-local-point-card" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Titik Pemulihan Lokal Sah</div>
                <div class="text-base font-black text-slate-900 dark:text-white mt-1 tabular-nums">{{ summary.backupView.localRecoveryPoint.age.text }}</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300 tabular-nums">{{ summary.backupView.localRecoveryPoint.timestamp }}</div>
                <div class="text-[10px] text-slate-700 dark:text-slate-200 mt-0.5">Jenis: {{ summary.backupView.localRecoveryPoint.backupTypeLabel }}</div>
              </div>

              <!-- Local & NAS Status -->
              <div data-testid="sh-backup-local-nas-card" class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Status Pembuatan Lokal &amp; Salinan NAS</div>
                <div class="mt-2 flex flex-wrap gap-1.5">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', summary.backupView.localStatusMeta.badgeClass]">
                    Lokal: {{ summary.backupView.localStatusMeta.label }}
                  </span>
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', summary.backupView.nasStatusMeta.badgeClass]">
                    NAS: {{ summary.backupView.nasStatusMeta.label }}
                  </span>
                </div>
                <div class="text-[10px] text-slate-600 dark:text-slate-300 mt-1.5 leading-relaxed">
                  Sumber dashboard belum menyediakan status eksplisit lokal/NAS dan tidak mengklaim NAS terverifikasi dari bukti salinan independen atau integritas.
                </div>
              </div>

              <!-- Integrity -->
              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Integritas Checksum &amp; HMAC</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.integrityMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ summary.backupView.integrityMeta.icon }}</span>
                  {{ summary.backupView.integrityMeta.label }}
                </span>
                <div class="text-[10px] text-slate-600 dark:text-slate-300 mt-1 leading-relaxed">{{ summary.backupView.integrityNote }}</div>
              </div>

              <!-- Independent Copy -->
              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Salinan Fisik Independen</div>
                <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.independentCopyMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ summary.backupView.independentCopyMeta.icon }}</span>
                  {{ summary.backupView.independentCopyMeta.label }}
                </span>
                <div class="text-[10px] text-slate-600 dark:text-slate-300 mt-1 leading-relaxed">{{ summary.backupView.independentCopyNote }}</div>
              </div>

              <!-- Restore Drill -->
              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Pengujian Pemulihan &amp; Tata Kelola RTO</div>
                <div class="mt-1.5 flex flex-wrap items-center gap-2">
                  <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', summary.backupView.restoreDrillMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ summary.backupView.restoreDrillMeta.icon }}</span>
                    {{ summary.backupView.restoreDrillMeta.label }}
                  </span>
                </div>
                <div class="text-[11px] text-slate-700 dark:text-slate-200 mt-1 tabular-nums">
                  Waktu uji: {{ summary.backupView.restoreDrillDate }} · Durasi aktual: <strong>{{ summary.backupView.restoreDrillDurationText }}</strong>
                </div>
                <div class="text-[10px] italic text-slate-600 dark:text-slate-300 mt-1">{{ summary.backupView.rtoProposedNote }}</div>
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
                  :disabled="accessRevoked"
                  @change="onEventFilterChange"
                  class="px-3 py-1.5 rounded-xl text-xs font-semibold bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-600 text-slate-800 dark:text-slate-100 disabled:opacity-40"
                >
                  <option v-for="opt in EVENT_STATUS_FILTERS" :key="opt.value" :value="opt.value">{{ opt.label }}</option>
                </select>
                <select
                  v-model="eventPriorityFilter"
                  aria-label="Filter prioritas kejadian"
                  data-testid="sh-events-priority-filter"
                  :disabled="accessRevoked"
                  @change="onEventFilterChange"
                  class="px-3 py-1.5 rounded-xl text-xs font-semibold bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-600 text-slate-800 dark:text-slate-100 disabled:opacity-40"
                >
                  <option v-for="opt in EVENT_PRIORITY_FILTERS" :key="opt.value" :value="opt.value">{{ opt.label }}</option>
                </select>
              </div>
              <span class="text-[11px] text-slate-600 dark:text-slate-300 px-2.5 py-1 rounded-lg bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-600">
                Aksi ACKNOWLEDGE &amp; RESOLVE belum tersedia (mode baca-saja).
              </span>
            </div>

            <div v-if="eventsError" data-testid="sh-events-error" class="p-3.5 rounded-xl bg-rose-50 dark:bg-rose-950 border border-rose-200 dark:border-rose-700 text-xs text-rose-900 dark:text-rose-100 flex items-center justify-between gap-2">
              <span>{{ eventsStaleDueToError ? 'Gagal memperbarui kejadian (menampilkan data lama): ' : '' }}{{ eventsError.message }}</span>
              <button v-if="!eventsError.revokeAccess && !accessRevoked" type="button" data-testid="sh-events-retry" :disabled="retryAfterRemainingSec > 0" @click="fetchEvents()" class="font-bold underline shrink-0 disabled:opacity-40 disabled:no-underline disabled:cursor-not-allowed">{{ retryAfterRemainingSec > 0 ? `Tunggu ${retryAfterRemainingSec} dtk` : 'Coba Lagi' }}</button>
            </div>

            <div v-if="isEventsLoading && !events" class="py-8 text-center text-xs text-slate-500 dark:text-slate-400">
              Memuat daftar kejadian...
            </div>
            <template v-else-if="events">
              <!-- Explicit Source Failure Warning (HTTP 200 with meta.sourceState != OK) -->
              <div
                v-if="events.sourceMeta?.isDegraded"
                data-testid="sh-events-source-warning"
                class="px-3.5 py-2.5 rounded-xl bg-amber-50 dark:bg-amber-950 border border-amber-300 dark:border-amber-700 text-xs text-amber-950 dark:text-amber-100 flex flex-col sm:flex-row sm:items-center justify-between gap-2"
              >
                <div class="flex items-start gap-2">
                  <span class="material-icons text-base text-amber-700 dark:text-amber-300 shrink-0 mt-0.5">warning</span>
                  <span>
                    <strong>Sumber Riwayat Kejadian Bermasalah ({{ events.sourceMeta.label }}):</strong>
                    {{ events.sourceMeta.message }}
                    <template v-if="events.items.length > 0"> Menampilkan sebagian data yang berhasil dibaca.</template>
                  </span>
                </div>
                <button v-if="!accessRevoked" type="button" data-testid="sh-events-source-retry" :disabled="retryAfterRemainingSec > 0" @click="fetchEvents()" class="font-bold underline shrink-0 disabled:opacity-40 disabled:no-underline disabled:cursor-not-allowed">{{ retryAfterRemainingSec > 0 ? `Tunggu ${retryAfterRemainingSec} dtk` : 'Coba Lagi' }}</button>
              </div>

              <div v-if="events.rejectedCount > 0" class="px-3 py-2 rounded-xl bg-amber-50 dark:bg-amber-950 border border-amber-300 dark:border-amber-700 text-[11px] text-amber-950 dark:text-amber-100">
                Data parsial: {{ events.rejectedCount }} entri kejadian tidak valid diabaikan.
              </div>
              <div class="border border-slate-200 dark:border-slate-700 rounded-xl overflow-x-auto">
                <table class="w-full min-w-[900px] text-left border-collapse text-[11px]">
                  <thead class="bg-slate-50 dark:bg-slate-800 text-slate-700 dark:text-slate-200 font-bold border-b border-slate-200 dark:border-slate-700">
                    <tr>
                      <th class="py-2.5 px-3">Prioritas &amp; Status</th>
                      <th class="py-2.5 px-3">Keterangan Insiden</th>
                      <th class="py-2.5 px-3">Mulai Gangguan</th>
                      <th class="py-2.5 px-3">Pertama Terdeteksi</th>
                      <th class="py-2.5 px-3">Deteksi / Respons</th>
                      <th class="py-2.5 px-3">PIC &amp; Tindakan Pertama</th>
                    </tr>
                  </thead>
                  <tbody class="divide-y divide-slate-100 dark:divide-slate-800 text-slate-700 dark:text-slate-200">
                    <tr v-if="events.items.length === 0">
                      <td colspan="6" data-testid="sh-events-empty-cell" class="py-8 text-center text-slate-600 dark:text-slate-300">
                        <template v-if="events.sourceMeta?.isDegraded">
                          Daftar kejadian tidak dapat dipastikan karena gangguan sumber data ({{ events.sourceMeta.label }}).
                        </template>
                        <template v-else-if="events.rejectedCount > 0">
                          Seluruh entri kejadian yang diterima tidak valid dan ditolak.
                        </template>
                        <template v-else>
                          Tidak ada kejadian yang tercatat untuk filter ini.
                        </template>
                      </td>
                    </tr>
                    <tr v-for="ev in events.items" :key="ev.eventId" class="hover:bg-slate-50/70 dark:hover:bg-slate-800/50">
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
                        <div v-if="ev.runbookRef" class="text-[10px] font-mono text-slate-500 dark:text-slate-400 mt-0.5">{{ ev.runbookRef }}</div>
                      </td>
                      <td class="py-2.5 px-3 whitespace-nowrap tabular-nums">{{ ev.incidentStartedText }}</td>
                      <td class="py-2.5 px-3 whitespace-nowrap tabular-nums">{{ ev.firstDetectedText }}</td>
                      <td class="py-2.5 px-3 whitespace-nowrap tabular-nums">
                        <div>Deteksi: {{ ev.detectionDelayText }}</div>
                        <div>Respons: {{ ev.officerResponseText }}</div>
                      </td>
                      <td class="py-2.5 px-3 max-w-xs">
                        <div class="font-semibold">{{ ev.pic }}</div>
                        <div class="text-slate-600 dark:text-slate-300">{{ ev.firstAction }}</div>
                      </td>
                    </tr>
                  </tbody>
                </table>
              </div>

              <!-- Pagination -->
              <div class="flex flex-wrap items-center justify-between gap-2 text-xs text-slate-600 dark:text-slate-300">
                <span data-testid="sh-events-page-info">
                  Halaman {{ events.pagination.page }} dari {{ Math.max(1, events.pagination.totalPages) }} ({{ events.pagination.totalItems }} kejadian)
                </span>
                <div class="flex items-center gap-2">
                  <button
                    type="button"
                    data-testid="sh-events-prev"
                    :disabled="events.pagination.page <= 1 || accessRevoked"
                    @click="changeEventPage(events.pagination.page - 1)"
                    class="px-3 py-1.5 rounded-lg border border-slate-200 dark:border-slate-600 bg-white dark:bg-slate-800 font-bold disabled:opacity-40"
                  >
                    Sebelumnya
                  </button>
                  <button
                    type="button"
                    data-testid="sh-events-next"
                    :disabled="events.pagination.page >= events.pagination.totalPages || accessRevoked"
                    @click="changeEventPage(events.pagination.page + 1)"
                    class="px-3 py-1.5 rounded-lg border border-slate-200 dark:border-slate-600 bg-white dark:bg-slate-800 font-bold disabled:opacity-40"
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
              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Versi Aplikasi &amp; Konsistensi Rilis</div>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.statusMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ releaseView.statusMeta.icon }}</span>
                  {{ releaseView.statusMeta.label }}
                </span>
                <div class="text-xs text-slate-800 dark:text-slate-100 mt-1">{{ releaseView.appVersionText }}</div>
                <div class="text-[11px] text-slate-600 dark:text-slate-300 tabular-nums">Waktu pengukuran: {{ releaseView.measuredAtText }}</div>
              </div>

              <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 space-y-2">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Kesesuaian Running Digest</div>
                <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', releaseView.runningDigestMeta.badgeClass]">
                  <span class="material-icons text-xs">{{ releaseView.runningDigestMeta.icon }}</span>
                  {{ releaseView.runningDigestLabel }}
                </span>
                <div v-if="releaseView.backupManifestVersionIgnored" class="text-[11px] text-slate-600 dark:text-slate-300">
                  Versi manifest backup diabaikan dan tidak dijadikan bukti versi aplikasi berjalan.
                </div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 space-y-1">
                <div class="text-[10px] font-bold uppercase text-slate-500 dark:text-slate-400">Active Release Pointer (Commit SHA)</div>
                <div class="font-mono text-xs text-slate-900 dark:text-white break-all">
                  {{ releaseView.activePointerSha || 'Belum diketahui' }}
                </div>
              </div>

              <div class="p-4 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-700 space-y-1">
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
import { formatBackupTimestampWib, getStatusMeta } from '../utils/backupStatus'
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

// Opaque local dark-mode banner classes (prevents translucent bleed over app-wide light background).
const OPAQUE_BANNER_BY_TONE = {
  emerald: 'bg-emerald-50 border-emerald-200 text-emerald-950 dark:bg-emerald-950 dark:border-emerald-700 dark:text-emerald-50',
  amber: 'bg-amber-50 border-amber-300 text-amber-950 dark:bg-amber-950 dark:border-amber-600 dark:text-amber-50',
  rose: 'bg-rose-50 border-rose-300 text-rose-950 dark:bg-rose-950 dark:border-rose-700 dark:text-rose-50',
  orange: 'bg-orange-50 border-orange-300 text-orange-950 dark:bg-orange-950 dark:border-orange-600 dark:text-orange-50',
  slate: 'bg-slate-50 border-slate-200 text-slate-900 dark:bg-slate-900 dark:border-slate-700 dark:text-slate-100',
}

const ICON_CLASS_BY_TONE = {
  emerald: 'text-emerald-600 dark:text-emerald-300',
  amber: 'text-amber-600 dark:text-amber-300',
  rose: 'text-rose-600 dark:text-rose-300',
  orange: 'text-orange-600 dark:text-orange-300',
  slate: 'text-slate-600 dark:text-slate-300',
}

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
const summaryStaleDueToError = ref(false)
const summaryFetchedAtText = ref('')
const isSummaryLoading = ref(false)

const trends = ref(null)
const trendsError = ref(null)
const trendsStaleDueToError = ref(false)
const trendsFetchedAtText = ref('')
const loadedTrendsQueryKey = ref('')
const isTrendsLoading = ref(false)

const events = ref(null)
const eventsError = ref(null)
const eventsStaleDueToError = ref(false)
const eventsFetchedAtText = ref('')
const loadedEventsQueryKey = ref('')
const isEventsLoading = ref(false)

const autoRefreshEnabled = ref(true)
const pollingStopped = ref(false)
const accessRevoked = ref(false)
const retryAfterRemainingSec = ref(0)

let pollTimer = null
let retryAfterTimer = null
let summaryAbort = null
let trendsAbort = null
let eventsAbort = null
let summaryReqId = 0
let trendsReqId = 0
let eventsReqId = 0
let summaryInFlight = false
let sessionGen = 0
let isDisposed = false
let isMountedActive = false
let retryAfterUntilMs = 0

const trendQueryKey = (range = selectedRange.value) => String(range)
const eventQueryKey = (
  status = eventStatusFilter.value,
  priority = eventPriorityFilter.value,
  page = eventPage.value,
) => `${status}|${priority}|${page}`

const clearRetryAfterTimer = () => {
  if (retryAfterTimer !== null) {
    clearInterval(retryAfterTimer)
    retryAfterTimer = null
  }
}

const updateRetryAfterRemaining = () => {
  const diffMs = retryAfterUntilMs - Date.now()
  if (diffMs <= 0) {
    retryAfterRemainingSec.value = 0
    retryAfterUntilMs = 0
    clearRetryAfterTimer()
    return false
  }
  retryAfterRemainingSec.value = Math.ceil(diffMs / 1000)
  return true
}

const isRateLimitBackoffActive = () => updateRetryAfterRemaining()

const sessionIdentity = () => (authStore ? `${authStore.user?.id ?? ''}:${authStore.user?.role ?? ''}` : '')
const isActiveContext = (expectedGen, expectedIdentity) =>
  !isDisposed
  && isMountedActive
  && expectedGen === sessionGen
  && !accessRevoked.value
  && featureEnabled.value
  && isAuthorizedAdmin.value
  && sessionIdentity() === expectedIdentity

const effectiveBannerMeta = computed(() => {
  if (!summary.value) return { ...getStatusMeta('UNKNOWN'), bannerClass: OPAQUE_BANNER_BY_TONE.slate, iconClass: ICON_CLASS_BY_TONE.slate }
  // Never keep a green HEALTHY banner as if cached/stale data were current.
  const baseMeta = (summaryStaleDueToError.value && summary.value.overallStatus !== 'CRITICAL')
    ? getStatusMeta('STALE')
    : summary.value.overallMeta
  return {
    ...baseMeta,
    bannerClass: OPAQUE_BANNER_BY_TONE[baseMeta.tone] || OPAQUE_BANNER_BY_TONE.slate,
    iconClass: ICON_CLASS_BY_TONE[baseMeta.tone] || ICON_CLASS_BY_TONE.slate,
  }
})

const effectiveBannerReason = computed(() => {
  if (!summary.value) return ''
  if (summaryStaleDueToError.value && summary.value.overallStatus !== 'CRITICAL') {
    return `Data belum berhasil diperbarui. Status terakhir yang sah adalah ${summary.value.overallMeta.label} (${summary.value.overallMeta.code}) pada ${summaryFetchedAtText.value || summary.value.generatedAtText}.`
  }
  return summary.value.overallReason
})

const backupBannerClass = computed(() => {
  const tone = summary.value?.backupView?.overallMeta?.tone || 'slate'
  return OPAQUE_BANNER_BY_TONE[tone] || OPAQUE_BANNER_BY_TONE.slate
})

const serviceView = computed(() => buildServiceRows(summary.value?.services ?? null))
const releaseView = computed(() => buildReleaseView(summary.value?.releaseIdentity ?? null, summary.value))
const trendChart = (seriesItem) => buildSvgTrendSegments(seriesItem.points)

const nowWib = () => formatBackupTimestampWib(new Date().toISOString())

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
  clearRetryAfterTimer()
  abortAllRequests()
  summary.value = null
  summaryError.value = null
  summaryStaleDueToError.value = false
  summaryFetchedAtText.value = ''
  isSummaryLoading.value = false
  trends.value = null
  trendsError.value = null
  trendsStaleDueToError.value = false
  trendsFetchedAtText.value = ''
  loadedTrendsQueryKey.value = ''
  isTrendsLoading.value = false
  events.value = null
  eventsError.value = null
  eventsStaleDueToError.value = false
  eventsFetchedAtText.value = ''
  loadedEventsQueryKey.value = ''
  isEventsLoading.value = false
  retryAfterUntilMs = 0
  retryAfterRemainingSec.value = 0
}

const revokeAccessAndClear = (mappedError) => {
  accessRevoked.value = true
  pollingStopped.value = true
  clearAllState()
  if (mappedError && !isDisposed) {
    summaryError.value = mappedError
  }
}

const applyRetryAfter = (mapped) => {
  if (mapped?.code === 'RATE_LIMITED' && mapped.retryAfterSec) {
    retryAfterUntilMs = Math.max(retryAfterUntilMs, Date.now() + mapped.retryAfterSec * 1000)
    updateRetryAfterRemaining()
    clearRetryAfterTimer()
    if (!isDisposed) {
      retryAfterTimer = setInterval(() => {
        if (isDisposed || !updateRetryAfterRemaining()) {
          clearRetryAfterTimer()
        }
      }, 1000)
    }
  }
}

const fetchSummary = async () => {
  if (isDisposed || !isMountedActive || accessRevoked.value || !featureEnabled.value || !isAuthorizedAdmin.value || summaryInFlight || isRateLimitBackoffActive()) return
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
    if (controller.signal.aborted || reqId !== summaryReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeSummaryPayload(raw)
    if (!parsed.ok) {
      summaryError.value = { code: 'INVALID_DATA', stopPolling: false, revokeAccess: false, message: parsed.error }
      summaryStaleDueToError.value = Boolean(summary.value)
    } else {
      summary.value = parsed.value
      summaryError.value = null
      summaryStaleDueToError.value = false
      summaryFetchedAtText.value = nowWib()
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== summaryReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    applyRetryAfter(mapped)
    if (mapped.revokeAccess) {
      revokeAccessAndClear(mapped)
      return
    }
    summaryError.value = mapped
    summaryStaleDueToError.value = Boolean(summary.value)
  } finally {
    if (reqId === summaryReqId) {
      summaryInFlight = false
      isSummaryLoading.value = false
      if (summaryAbort === controller) summaryAbort = null
    }
  }
}

const fetchTrends = async () => {
  if (isDisposed || !isMountedActive || accessRevoked.value || !featureEnabled.value || !isAuthorizedAdmin.value || isRateLimitBackoffActive()) return
  const reqRange = selectedRange.value
  const reqQueryKey = trendQueryKey(reqRange)
  if (trendsAbort) trendsAbort.abort()
  const controller = new AbortController()
  trendsAbort = controller
  const reqId = ++trendsReqId
  const gen = sessionGen
  const id = sessionIdentity()
  isTrendsLoading.value = true

  try {
    const raw = await systemHealthService.getTrends(reqRange, { signal: controller.signal })
    if (controller.signal.aborted || reqId !== trendsReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeTrendsPayload(raw)
    if (!parsed.ok) {
      trendsError.value = { code: 'INVALID_DATA', revokeAccess: false, message: parsed.error }
      if (loadedTrendsQueryKey.value === reqQueryKey && trends.value) {
        trendsStaleDueToError.value = true
      } else {
        trends.value = null
        trendsStaleDueToError.value = false
        trendsFetchedAtText.value = ''
        loadedTrendsQueryKey.value = ''
      }
    } else {
      trends.value = parsed.value
      loadedTrendsQueryKey.value = reqQueryKey
      trendsError.value = null
      trendsStaleDueToError.value = false
      trendsFetchedAtText.value = nowWib()
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== trendsReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    applyRetryAfter(mapped)
    if (mapped.revokeAccess) {
      revokeAccessAndClear(mapped)
      return
    }
    trendsError.value = mapped
    if (loadedTrendsQueryKey.value === reqQueryKey && trends.value) {
      trendsStaleDueToError.value = true
    } else {
      trends.value = null
      trendsStaleDueToError.value = false
      trendsFetchedAtText.value = ''
      loadedTrendsQueryKey.value = ''
    }
  } finally {
    if (reqId === trendsReqId) {
      isTrendsLoading.value = false
      if (trendsAbort === controller) trendsAbort = null
    }
  }
}

const fetchEvents = async () => {
  if (isDisposed || !isMountedActive || accessRevoked.value || !featureEnabled.value || !isAuthorizedAdmin.value || isRateLimitBackoffActive()) return
  const reqStatus = eventStatusFilter.value
  const reqPriority = eventPriorityFilter.value
  const reqPage = eventPage.value
  const reqQueryKey = eventQueryKey(reqStatus, reqPriority, reqPage)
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
        page: reqPage,
        limit: 20,
        status: reqStatus,
        priority: reqPriority !== 'ALL' ? reqPriority : undefined,
      },
      { signal: controller.signal },
    )
    if (controller.signal.aborted || reqId !== eventsReqId || !isActiveContext(gen, id)) return
    const parsed = normalizeEventsPayload(raw)
    if (!parsed.ok) {
      eventsError.value = { code: 'INVALID_DATA', revokeAccess: false, message: parsed.error }
      if (loadedEventsQueryKey.value === reqQueryKey && events.value) {
        eventsStaleDueToError.value = true
      } else {
        events.value = null
        eventsStaleDueToError.value = false
        eventsFetchedAtText.value = ''
        loadedEventsQueryKey.value = ''
      }
    } else {
      events.value = parsed.value
      loadedEventsQueryKey.value = reqQueryKey
      eventsError.value = null
      eventsStaleDueToError.value = false
      eventsFetchedAtText.value = nowWib()
    }
  } catch (err) {
    if (controller.signal.aborted || err?.name === 'CanceledError' || err?.code === 'ERR_CANCELED') return
    if (reqId !== eventsReqId || !isActiveContext(gen, id)) return
    const mapped = mapSystemHealthApiError(err)
    applyRetryAfter(mapped)
    if (mapped.revokeAccess) {
      revokeAccessAndClear(mapped)
      return
    }
    eventsError.value = mapped
    if (loadedEventsQueryKey.value === reqQueryKey && events.value) {
      eventsStaleDueToError.value = true
    } else {
      events.value = null
      eventsStaleDueToError.value = false
      eventsFetchedAtText.value = ''
      loadedEventsQueryKey.value = ''
    }
  } finally {
    if (reqId === eventsReqId) {
      isEventsLoading.value = false
      if (eventsAbort === controller) eventsAbort = null
    }
  }
}

const refreshActiveTabData = async (expectedGen, expectedId) => {
  if (!isActiveContext(expectedGen, expectedId) || pollingStopped.value) return
  if (activeTab.value === 'ringkasan' && !isTrendsLoading.value) {
    await fetchTrends()
  } else if (activeTab.value === 'kejadian' && !isEventsLoading.value) {
    await fetchEvents()
  }
}

const refreshAll = async () => {
  if (isDisposed || !isMountedActive || accessRevoked.value || !featureEnabled.value || !isAuthorizedAdmin.value || isRateLimitBackoffActive()) return
  const gen = sessionGen
  const id = sessionIdentity()
  await fetchSummary()
  if (!isActiveContext(gen, id) || pollingStopped.value) return
  await refreshActiveTabData(gen, id)
}

const runPollTick = async () => {
  if (isDisposed || !isMountedActive || accessRevoked.value || pollingStopped.value || !autoRefreshEnabled.value) {
    stopPolling()
    return
  }
  if (typeof document !== 'undefined' && document.hidden) {
    stopPolling()
    return
  }
  if (Date.now() < retryAfterUntilMs) return
  const gen = sessionGen
  const id = sessionIdentity()
  await fetchSummary()
  if (!isActiveContext(gen, id) || pollingStopped.value) return
  await refreshActiveTabData(gen, id)
}

const startPollingIfAllowed = () => {
  stopPolling()
  if (
    isDisposed
    || !isMountedActive
    || accessRevoked.value
    || !autoRefreshEnabled.value
    || pollingStopped.value
    || !featureEnabled.value
    || !isAuthorizedAdmin.value
    || (typeof document !== 'undefined' && document.hidden)
  ) {
    return
  }
  pollTimer = setInterval(() => {
    runPollTick()
  }, SYSTEM_HEALTH_POLL_INTERVAL_MS)
}

const toggleAutoRefresh = () => {
  if (accessRevoked.value || !featureEnabled.value || !isAuthorizedAdmin.value) return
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
  if (accessRevoked.value || isDisposed || !isMountedActive || !featureEnabled.value || !isAuthorizedAdmin.value || isRateLimitBackoffActive()) return
  if (tabId === 'ringkasan' && loadedTrendsQueryKey.value !== trendQueryKey() && !isTrendsLoading.value) {
    fetchTrends()
  } else if (tabId === 'kejadian' && loadedEventsQueryKey.value !== eventQueryKey() && !isEventsLoading.value) {
    fetchEvents()
  }
}

const selectTrendRange = (range) => {
  if (accessRevoked.value || isDisposed || !isMountedActive) return
  selectedRange.value = range
  if (loadedTrendsQueryKey.value !== trendQueryKey(range)) {
    trends.value = null
    trendsError.value = null
    trendsStaleDueToError.value = false
    trendsFetchedAtText.value = ''
    loadedTrendsQueryKey.value = ''
  }
  if (!isRateLimitBackoffActive()) fetchTrends()
}

const onEventFilterChange = () => {
  if (accessRevoked.value || isDisposed || !isMountedActive) return
  eventPage.value = 1
  if (loadedEventsQueryKey.value !== eventQueryKey()) {
    events.value = null
    eventsError.value = null
    eventsStaleDueToError.value = false
    eventsFetchedAtText.value = ''
    loadedEventsQueryKey.value = ''
  }
  if (!isRateLimitBackoffActive()) fetchEvents()
}

const changeEventPage = (nextPage) => {
  if (accessRevoked.value || isDisposed || !isMountedActive || nextPage < 1) return
  eventPage.value = nextPage
  if (loadedEventsQueryKey.value !== eventQueryKey()) {
    events.value = null
    eventsError.value = null
    eventsStaleDueToError.value = false
    eventsFetchedAtText.value = ''
    loadedEventsQueryKey.value = ''
  }
  if (!isRateLimitBackoffActive()) fetchEvents()
}

const handleVisibilityChange = () => {
  if (typeof document === 'undefined' || isDisposed || !isMountedActive) return
  if (document.hidden) {
    stopPolling()
  } else if (!accessRevoked.value && autoRefreshEnabled.value && !pollingStopped.value && featureEnabled.value && isAuthorizedAdmin.value) {
    const gen = sessionGen
    const id = sessionIdentity()
    if (Date.now() >= retryAfterUntilMs) {
      refreshAll().then(() => {
        if (isActiveContext(gen, id)) startPollingIfAllowed()
      })
    } else {
      startPollingIfAllowed()
    }
  }
}

if (authStore) {
  watch(
    () => [authStore.isAuthenticated, authStore.token, authStore.user?.id, authStore.user?.role],
    ([isAuth, token, userId, role], prev) => {
      const changedIdentityOrRole = prev && (userId !== prev[2] || role !== prev[3])
      if (!isAuth || !token || role !== 'ADMIN' || changedIdentityOrRole) {
        revokeAccessAndClear(null)
        if (isAuth && token && role === 'ADMIN' && changedIdentityOrRole && !isDisposed && isMountedActive && featureEnabled.value) {
          // Fresh ADMIN account logged in: re-enable context cleanly.
          accessRevoked.value = false
          pollingStopped.value = false
          const gen = sessionGen
          const id = sessionIdentity()
          refreshAll().then(() => {
            if (isActiveContext(gen, id)) startPollingIfAllowed()
          })
        }
      }
    },
  )
}

onMounted(() => {
  isDisposed = false
  isMountedActive = true
  if (typeof document !== 'undefined') {
    document.addEventListener('visibilitychange', handleVisibilityChange)
  }
  if (featureEnabled.value && isAuthorizedAdmin.value && !accessRevoked.value) {
    const gen = sessionGen
    const id = sessionIdentity()
    refreshAll().then(() => {
      if (isActiveContext(gen, id)) startPollingIfAllowed()
    })
  }
})

onBeforeUnmount(() => {
  isDisposed = true
  isMountedActive = false
  if (typeof document !== 'undefined') {
    document.removeEventListener('visibilitychange', handleVisibilityChange)
  }
  clearAllState()
})
</script>
