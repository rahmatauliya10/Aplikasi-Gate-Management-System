<template>
  <Teleport to="body">
    <div
      v-if="isOpen"
      class="fixed inset-0 z-50 flex items-center justify-center p-2 sm:p-4 bg-slate-900/60 backdrop-blur-sm animate-fadeIn"
    >
      <div
        role="dialog"
        aria-modal="true"
        aria-labelledby="backup-modal-title"
        class="w-full max-w-6xl bg-white dark:bg-slate-900 rounded-2xl shadow-2xl border border-slate-200 dark:border-slate-800 overflow-hidden flex flex-col max-h-[92vh]"
      >
        <!-- Modal Header -->
        <div class="px-4 sm:px-6 py-4 border-b border-slate-100 dark:border-slate-800 flex items-center justify-between gap-3 bg-slate-50/70 dark:bg-slate-800/40 shrink-0">
          <div class="flex items-center gap-3 min-w-0">
            <div class="w-10 h-10 rounded-xl bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-200 flex items-center justify-center shrink-0 border border-slate-200 dark:border-slate-700">
              <span class="material-icons text-xl">storage</span>
            </div>
            <div class="min-w-0">
              <h3 id="backup-modal-title" class="text-sm sm:text-base font-bold text-slate-900 dark:text-white truncate">
                Status Backup &amp; Pemulihan Database
              </h3>
              <p class="text-[11px] sm:text-xs text-slate-500 dark:text-slate-400 font-medium">
                Sistem Perlindungan Data GMS (Penyimpanan Lokal &amp; Salinan NAS — lokasi independen diverifikasi terpisah)
              </p>
            </div>
          </div>
          <button
            type="button"
            aria-label="Tutup modal backup"
            :disabled="isRestoring && !isRestoreCompleted"
            :title="isRestoring && !isRestoreCompleted ? 'Tunggu proses restore selesai sebelum menutup jendela' : 'Tutup modal backup'"
            @click="closeModal"
            class="w-8 h-8 rounded-lg text-slate-500 hover:text-slate-700 dark:hover:text-slate-200 hover:bg-slate-100 dark:hover:bg-slate-800 flex items-center justify-center transition-colors shrink-0 disabled:opacity-40 disabled:cursor-not-allowed"
          >
            <span class="material-icons text-lg">close</span>
          </button>
        </div>

        <!-- Navigation Tabs -->
        <div class="flex border-b border-slate-100 dark:border-slate-800 px-3 sm:px-6 pt-3 gap-3 sm:gap-6 bg-slate-50/30 dark:bg-slate-800/10 shrink-0 overflow-x-auto">
          <button
            type="button"
            @click="activeTab = 'dashboard'"
            :class="[
              'pb-3 text-[11px] sm:text-xs font-bold transition-all border-b-2 flex items-center gap-1 sm:gap-1.5 whitespace-nowrap',
              activeTab === 'dashboard'
                ? 'border-emerald-600 text-emerald-700 dark:text-emerald-400'
                : 'border-transparent text-slate-500 hover:text-slate-700 dark:hover:text-slate-300'
            ]"
          >
            <span class="material-icons text-base">dashboard</span>
            Status &amp; Riwayat Backup
          </button>
          <button
            type="button"
            @click="activeTab = 'restore'"
            :class="[
              'pb-3 text-[11px] sm:text-xs font-bold transition-all border-b-2 flex items-center gap-1 sm:gap-1.5 whitespace-nowrap',
              activeTab === 'restore'
                ? 'border-emerald-600 text-emerald-700 dark:text-emerald-400'
                : 'border-transparent text-slate-500 hover:text-slate-700 dark:hover:text-slate-300'
            ]"
          >
            <span class="material-icons text-base">cloud_upload</span>
            Pemulihan Data (Restore)
          </button>
        </div>

        <!-- Scrollable Body Content -->
        <div class="p-4 sm:p-6 space-y-5 overflow-y-auto flex-1">
          <!-- Action Feedback Banner -->
          <div
            v-if="statusMessage.text"
            role="status"
            data-testid="action-feedback-banner"
            :class="[
              'p-3.5 rounded-xl text-xs font-medium flex items-start gap-2.5 border',
              statusMessage.type === 'error'
                ? 'bg-rose-50 dark:bg-rose-950/30 text-rose-800 dark:text-rose-200 border-rose-200 dark:border-rose-800'
                : statusMessage.type === 'warning'
                  ? 'bg-amber-50 dark:bg-amber-950/30 text-amber-900 dark:text-amber-200 border-amber-200 dark:border-amber-800'
                  : 'bg-emerald-50 dark:bg-emerald-950/30 text-emerald-800 dark:text-emerald-200 border-emerald-200 dark:border-emerald-800'
            ]"
          >
            <span class="material-icons text-lg shrink-0 mt-0.5">
              {{ statusMessage.type === 'error' ? 'error_outline' : statusMessage.type === 'warning' ? 'warning' : 'check_circle' }}
            </span>
            <div class="flex-1">{{ statusMessage.text }}</div>
          </div>

          <!-- TAB 1: DASHBOARD & HISTORY -->
          <div v-if="activeTab === 'dashboard'" class="space-y-5">
            <!-- Loading State -->
            <div
              v-if="isLoading"
              data-testid="backup-loading-state"
              class="p-6 rounded-2xl border border-slate-200 dark:border-slate-800 bg-slate-50 dark:bg-slate-800/40 flex items-center justify-center gap-3 text-slate-600 dark:text-slate-300"
            >
              <span class="material-icons text-xl animate-spin">refresh</span>
              <span class="text-xs font-semibold">Memuat status backup dan bukti pemantauan terbaru...</span>
            </div>

            <template v-else>
              <!-- Load Error Banner with Retry -->
              <div
                v-if="loadError"
                role="alert"
                data-testid="backup-load-error"
                class="p-4 rounded-2xl border border-rose-200 dark:border-rose-800 bg-rose-50/80 dark:bg-rose-950/30 text-rose-900 dark:text-rose-100 flex flex-col sm:flex-row sm:items-center justify-between gap-3"
              >
                <div class="flex items-start gap-2.5">
                  <span class="material-icons text-rose-600 dark:text-rose-400 text-xl shrink-0 mt-0.5">error_outline</span>
                  <div class="text-xs">
                    <div class="font-bold">Gagal Memuat Data Backup</div>
                    <p class="mt-0.5 opacity-90">{{ loadError.message }}</p>
                  </div>
                </div>
                <button
                  type="button"
                  data-testid="retry-load-btn"
                  @click="loadData"
                  class="px-3.5 py-2 rounded-xl bg-rose-600 hover:bg-rose-500 text-white text-xs font-bold transition-colors flex items-center justify-center gap-1.5 shrink-0"
                >
                  <span class="material-icons text-sm">refresh</span>
                  Coba Lagi
                </button>
              </div>

              <!-- 1. Status Perlindungan Data Banner -->
              <div
                data-testid="overall-status-banner"
                :class="[
                  'p-4 rounded-2xl border flex flex-col lg:flex-row lg:items-center justify-between gap-4',
                  view.overallMeta.bannerClass
                ]"
              >
                <div class="flex items-start gap-3 min-w-0">
                  <span class="material-icons text-2xl shrink-0 mt-0.5" :class="view.overallMeta.textClass">
                    {{ view.overallMeta.icon }}
                  </span>
                  <div class="min-w-0">
                    <div class="flex flex-wrap items-center gap-2">
                      <span class="text-xs font-black uppercase tracking-wider">Status Perlindungan Data</span>
                      <span
                        data-testid="overall-status-badge"
                        :class="['px-2.5 py-0.5 rounded-md text-[11px] font-bold inline-flex items-center gap-1', view.overallMeta.solidBadgeClass]"
                      >
                        {{ view.overallMeta.label }} ({{ view.overallMeta.code }})
                      </span>
                      <span class="px-2 py-0.5 rounded-md text-[10px] font-semibold bg-white/70 dark:bg-slate-900/50 border border-slate-300/40 dark:border-slate-700">
                        Sumber: {{ view.sourceLabel }}
                      </span>
                    </div>
                    <p class="text-xs opacity-90 mt-1">{{ view.overallReason }}</p>
                    <p v-if="view.sourceConflictNote && view.sourceConflictNote !== view.overallReason" data-testid="source-conflict-note" class="text-[11px] font-semibold mt-1 opacity-95">
                      {{ view.sourceConflictNote }}
                    </p>
                  </div>
                </div>

                <div class="flex flex-wrap items-center gap-2 shrink-0">
                  <button
                    type="button"
                    @click="handleTriggerBackup"
                    :disabled="isActionLoading"
                    class="px-3.5 py-2 rounded-xl bg-emerald-600 hover:bg-emerald-500 active:bg-emerald-700 text-white text-xs font-bold transition-all flex items-center gap-1.5 disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <span v-if="isActionLoading" class="material-icons text-sm animate-spin">refresh</span>
                    <span v-else class="material-icons text-sm">backup</span>
                    Backup Now
                  </button>
                  <button
                    type="button"
                    @click="handleDownloadSnapshot"
                    :disabled="isActionLoading"
                    class="px-3.5 py-2 rounded-xl bg-white dark:bg-slate-800 border border-slate-300 dark:border-slate-700 hover:bg-slate-50 dark:hover:bg-slate-700 text-slate-700 dark:text-slate-200 text-xs font-bold transition-colors flex items-center gap-1.5 disabled:opacity-50 disabled:cursor-not-allowed"
                  >
                    <span v-if="isActionLoading" class="material-icons text-sm animate-spin">refresh</span>
                    <span v-else class="material-icons text-sm">file_download</span>
                    Export JSON (Terkini)
                  </button>
                </div>
              </div>

              <!-- Kualitas Data Monitoring (Separate from Backup Protection Status) -->
              <div
                v-if="monitoringState === 'OK' || monitoringNotice"
                data-testid="monitoring-quality-panel"
                :class="[
                  'px-3.5 py-2.5 rounded-xl border text-[11px] flex flex-col sm:flex-row sm:items-center justify-between gap-2',
                  monitoringState === 'OK' && view.dataQuality.overall === 'HEALTHY'
                    ? 'bg-slate-50 dark:bg-slate-800/40 border-slate-200 dark:border-slate-700 text-slate-700 dark:text-slate-300'
                    : monitoringState === 'OK' && view.dataQuality.overall === 'STALE'
                      ? 'bg-orange-50/80 dark:bg-orange-950/30 border-orange-200 dark:border-orange-800 text-orange-900 dark:text-orange-200'
                      : monitoringState === 'UNAUTHORIZED' || monitoringState === 'FORBIDDEN' || (monitoringState === 'OK' && view.dataQuality.overall === 'PARTIAL')
                        ? 'bg-amber-50/80 dark:bg-amber-950/30 border-amber-200 dark:border-amber-800 text-amber-900 dark:text-amber-200'
                        : 'bg-slate-50 dark:bg-slate-800/40 border-slate-200 dark:border-slate-700 text-slate-700 dark:text-slate-300'
                ]"
              >
                <div class="flex items-start gap-2 min-w-0">
                  <span class="material-icons text-sm shrink-0 mt-0.5">
                    {{ monitoringState === 'OK' ? view.dataQuality.meta.icon : 'info' }}
                  </span>
                  <div class="min-w-0">
                    <span class="font-bold">Kualitas Data Monitoring:</span>
                    <span v-if="monitoringNotice" data-testid="monitoring-notice" class="ml-1">{{ monitoringNotice }}</span>
                    <span v-else-if="view.dataQuality.warningText" class="ml-1">{{ view.dataQuality.warningText }}</span>
                    <span v-else class="ml-1">Seluruh sumber pemantauan segar dan valid.</span>
                  </div>
                </div>
                <span
                  v-if="monitoringState === 'OK'"
                  data-testid="data-quality-badge"
                  :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold shrink-0', view.dataQuality.meta.badgeClass]"
                >
                  {{ view.dataQuality.meta.label }} ({{ view.dataQuality.overall }})
                </span>
              </div>

              <!-- Active Automatic Backup Failure Alert -->
              <div
                v-if="view.activeAutoFailure.visible"
                data-testid="active-auto-failure-banner"
                class="px-3.5 py-2.5 rounded-xl border border-rose-200 dark:border-rose-800 bg-rose-50/80 dark:bg-rose-950/30 text-rose-900 dark:text-rose-100 text-xs flex items-start gap-2"
              >
                <span class="material-icons text-base text-rose-600 dark:text-rose-400 shrink-0 mt-0.5">cancel</span>
                <div>
                  <span class="font-bold">Kegagalan Backup Otomatis Aktif:</span>
                  {{ view.activeAutoFailure.reason }} ({{ view.activeAutoFailure.timestamp }})
                </div>
              </div>

              <!-- Key Protection & Timing Cards -->
              <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-4 gap-3.5">
                <div class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Target RPO Resmi</div>
                  <div class="text-lg font-black text-slate-900 dark:text-white mt-1">{{ view.targetRpoHours }} Jam</div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">Target interval 6 jam</div>
                </div>

                <div data-testid="card-auto-backup" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="flex items-center justify-between gap-1">
                    <span class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Backup Otomatis Terakhir</span>
                    <span
                      v-if="view.automaticBackup.isOverdue"
                      data-testid="auto-overdue-badge"
                      class="px-1.5 py-0.5 rounded text-[10px] font-bold border bg-amber-100 text-amber-800 border-amber-200 dark:bg-amber-950/60 dark:text-amber-300 dark:border-amber-800"
                    >
                      Terlambat
                    </span>
                  </div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.automaticBackup.age.text }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    {{ view.automaticBackup.timestamp }}
                  </div>
                  <div v-if="view.automaticBackup.isOverdue && view.automaticBackup.overdueText" class="text-[11px] font-semibold text-amber-700 dark:text-amber-400 mt-1">
                    Melewati target 6 jam sebesar {{ view.automaticBackup.overdueText }}
                  </div>
                </div>

                <div data-testid="card-local-recovery-point" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Titik Pemulihan Lokal</div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.localRecoveryPoint.age.text }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    {{ view.localRecoveryPoint.timestamp }}
                  </div>
                  <div class="text-[10px] text-slate-600 dark:text-slate-300 mt-1 font-medium">
                    Jenis: {{ view.localRecoveryPoint.backupTypeLabel }}
                  </div>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-0.5">
                    {{ view.localRecoveryPoint.sourceNote }}
                  </div>
                </div>

                <div data-testid="card-storage" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/40 border border-slate-200/80 dark:border-slate-800">
                  <div class="text-[11px] font-bold text-slate-500 dark:text-slate-400 uppercase">Kapasitas Penyimpanan</div>
                  <div class="text-base font-black text-slate-900 dark:text-white mt-1">
                    {{ view.storage.known && view.storage.percent !== null ? view.storage.percent + '% terpakai' : 'Belum diketahui' }}
                  </div>
                  <div class="text-[11px] text-slate-500 dark:text-slate-400 mt-0.5">
                    Sisa ruang: {{ view.storage.freeText }}
                  </div>
                </div>
              </div>

              <!-- Separated Evidence Matrix -->
              <div class="grid grid-cols-1 sm:grid-cols-2 lg:grid-cols-5 gap-3">
                <div data-testid="card-local-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Backup Lokal</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.localStatusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.localStatusMeta.icon }}</span>
                    {{ view.localStatusMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">Pembuatan file di penyimpanan lokal.</div>
                </div>

                <div data-testid="card-nas-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Salinan NAS</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.nasStatusMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.nasStatusMeta.icon }}</span>
                    {{ view.nasStatusMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">Salinan NAS bukan otomatis salinan independen.</div>
                </div>

                <div data-testid="card-integrity-status" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Integritas Data</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.integrityMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.integrityMeta.icon }}</span>
                    {{ view.integrityMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">{{ view.integrityNote }}</div>
                </div>

                <div data-testid="card-independent-copy" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Salinan Independen</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.independentCopyMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.independentCopyMeta.icon }}</span>
                    {{ view.independentCopyMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">{{ view.independentCopyNote }}</div>
                </div>

                <div data-testid="card-restore-drill" class="p-3.5 rounded-xl bg-white dark:bg-slate-900 border border-slate-200 dark:border-slate-800">
                  <div class="text-[10px] font-bold text-slate-500 dark:text-slate-400 uppercase">Pengujian Pemulihan</div>
                  <span :class="['mt-1.5 inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[11px] font-bold', view.restoreDrillMeta.badgeClass]">
                    <span class="material-icons text-xs">{{ view.restoreDrillMeta.icon }}</span>
                    {{ view.restoreDrillMeta.label }}
                  </span>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-1.5">
                    {{ view.restoreDrillDate }}
                    <span v-if="view.restoreDrillDurationText !== 'Belum diketahui'"> · {{ view.restoreDrillDurationText }}</span>
                  </div>
                  <div class="text-[10px] text-slate-500 dark:text-slate-400 mt-0.5">Sumber: {{ view.restoreDrillSource }}</div>
                  <div v-if="view.restoreDrillConflictNote" class="text-[10px] font-semibold text-amber-700 dark:text-amber-400 mt-1">
                    {{ view.restoreDrillConflictNote }}
                  </div>
                </div>
              </div>

              <!-- Separated Latest Attempts Strip -->
              <div data-testid="attempts-strip" class="grid grid-cols-1 md:grid-cols-3 gap-2.5 px-3.5 py-3 rounded-xl bg-slate-50/80 dark:bg-slate-800/30 border border-slate-200/70 dark:border-slate-800 text-[11px] text-slate-600 dark:text-slate-400">
                <div class="flex flex-col gap-0.5">
                  <span class="font-bold text-slate-700 dark:text-slate-300">Percobaan Otomatis Terakhir</span>
                  <span data-testid="attempt-auto-time">{{ view.automaticBackup.latestAttemptAt }}</span>
                  <span :class="['w-fit inline-flex items-center gap-1 px-1.5 py-0.5 rounded border text-[10px] font-bold mt-0.5', getStatusMeta(view.automaticBackup.latestAttemptStatus).badgeClass]">
                    {{ getStatusMeta(view.automaticBackup.latestAttemptStatus).label }}
                  </span>
                </div>
                <div class="flex flex-col gap-0.5">
                  <span class="font-bold text-slate-700 dark:text-slate-300">Percobaan Manual Terakhir</span>
                  <span data-testid="attempt-manual-time">{{ view.latestManualAttempt.timestamp }}</span>
                  <span :class="['w-fit inline-flex items-center gap-1 px-1.5 py-0.5 rounded border text-[10px] font-bold mt-0.5', getStatusMeta(view.latestManualAttempt.status).badgeClass]">
                    {{ getStatusMeta(view.latestManualAttempt.status).label }}
                  </span>
                </div>
                <div class="flex flex-col gap-0.5">
                  <span class="font-bold text-slate-700 dark:text-slate-300">Percobaan Seluruh Jenis Terakhir</span>
                  <span data-testid="attempt-any-time">{{ view.latestAttemptAny.timestamp }} ({{ view.latestAttemptAny.backupTypeLabel }})</span>
                  <span :class="['w-fit inline-flex items-center gap-1 px-1.5 py-0.5 rounded border text-[10px] font-bold mt-0.5', getStatusMeta(view.latestAttemptAny.status).badgeClass]">
                    {{ getStatusMeta(view.latestAttemptAny.status).label }}
                  </span>
                </div>
              </div>
              <p class="text-[10px] italic text-slate-500 dark:text-slate-400 -mt-3">{{ view.rtoProposedNote }}</p>

              <!-- Corrupt History Partial Warning -->
              <div
                v-if="historyLoadError || historyMeta.isCorruptPayload || historyMeta.rejectedCount > 0"
                data-testid="history-warning-banner"
                class="px-3.5 py-2.5 rounded-xl border border-amber-200 dark:border-amber-800 bg-amber-50/80 dark:bg-amber-950/30 text-amber-900 dark:text-amber-200 text-xs flex items-start gap-2"
              >
                <span class="material-icons text-base text-amber-600 dark:text-amber-400 shrink-0 mt-0.5">warning</span>
                <div class="flex-1 flex flex-col sm:flex-row sm:items-center justify-between gap-2">
                  <span v-if="historyLoadError">{{ historyLoadError.message }}</span>
                  <span v-else-if="historyMeta.isCorruptPayload">Format data riwayat backup tidak valid atau rusak.</span>
                  <span v-else>
                    Data riwayat parsial: {{ historyMeta.rejectedCount }} entri rusak atau duplikat ditolak.
                  </span>
                  <button
                    v-if="historyLoadError"
                    type="button"
                    data-testid="retry-history-btn"
                    @click="loadData"
                    class="px-2.5 py-1 rounded-lg bg-amber-600 hover:bg-amber-500 text-white text-[11px] font-bold shrink-0 w-fit"
                  >
                    Coba Lagi
                  </button>
                </div>
              </div>

              <!-- Official Backup History Table -->
              <div class="space-y-3">
                <div class="flex items-center justify-between gap-2">
                  <h4 class="text-xs font-bold text-slate-900 dark:text-white uppercase tracking-wider flex items-center gap-1.5">
                    <span class="material-icons text-sm text-slate-500">history</span>
                    Riwayat Backup Server
                  </h4>
                  <button
                    type="button"
                    @click="loadData"
                    :disabled="isLoading"
                    class="text-xs font-semibold text-emerald-700 dark:text-emerald-400 hover:underline flex items-center gap-1 disabled:opacity-50"
                  >
                    <span class="material-icons text-sm">refresh</span> Muat Ulang
                  </button>
                </div>

                <div class="border border-slate-200 dark:border-slate-800 rounded-xl overflow-x-auto">
                  <table class="w-full min-w-[800px] text-left border-collapse text-[11px]">
                    <thead class="bg-slate-50 dark:bg-slate-800/70 text-slate-600 dark:text-slate-300 font-bold border-b border-slate-200 dark:border-slate-800">
                      <tr>
                        <th class="py-2.5 px-2.5">Tanggal &amp; Waktu (WIB)</th>
                        <th class="py-2.5 px-2.5">Jenis Backup</th>
                        <th class="py-2.5 px-2.5">Jumlah Record</th>
                        <th class="py-2.5 px-2.5">Status Lokal</th>
                        <th class="py-2.5 px-2.5">Status NAS</th>
                        <th class="py-2.5 px-2.5">Integritas Data</th>
                        <th class="py-2.5 px-2.5">Ukuran File</th>
                        <th class="py-2.5 px-2.5">Keterangan</th>
                        <th class="py-2.5 px-2.5 text-right w-32">Aksi</th>
                      </tr>
                    </thead>
                    <tbody class="divide-y divide-slate-100 dark:divide-slate-800 text-slate-700 dark:text-slate-300">
                      <tr v-if="backupHistory.length === 0">
                        <td colspan="9" class="py-6 text-center text-slate-500 dark:text-slate-400">
                          {{
                            historyLoadError || loadError
                              ? 'Riwayat backup gagal dimuat.'
                              : historyMeta.isCorruptPayload || historyMeta.rejectedCount > 0
                                ? 'Data riwayat backup tidak valid atau rusak.'
                                : 'Belum ada riwayat backup yang tercatat.'
                          }}
                        </td>
                      </tr>
                      <tr
                        v-for="item in backupHistory"
                        :key="item.backupId"
                        class="hover:bg-slate-50/70 dark:hover:bg-slate-800/30 transition-colors"
                      >
                        <td class="py-2.5 px-2.5 font-medium whitespace-nowrap">
                          {{ formatBackupTimestampWib(item.createdAt) }}
                        </td>
                        <td class="py-2.5 px-2.5 whitespace-nowrap">
                          <span class="px-2 py-0.5 rounded-md text-[10px] font-bold bg-slate-100 dark:bg-slate-800 text-slate-700 dark:text-slate-300 border border-slate-200 dark:border-slate-700">
                            {{ getBackupTypeLabel(item.backupType) }}
                          </span>
                        </td>
                        <td class="py-2.5 px-2.5 text-[11px] whitespace-nowrap">
                          {{ formatBackupRecordCount(item.recordCounts) }}
                        </td>
                        <td class="py-2.5 px-2.5 whitespace-nowrap">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(item.localStatus).badgeClass]">
                            <span class="material-icons text-xs">{{ getStatusMeta(item.localStatus).icon }}</span>
                            {{ getStatusMeta(item.localStatus).label }}
                          </span>
                        </td>
                        <td class="py-2.5 px-2.5 whitespace-nowrap">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(item.offsiteStatus).badgeClass]">
                            <span class="material-icons text-xs">{{ getStatusMeta(item.offsiteStatus).icon }}</span>
                            {{ getStatusMeta(item.offsiteStatus).label }}
                          </span>
                        </td>
                        <td class="py-2.5 px-2.5 text-[11px]">
                          <span :class="['inline-flex items-center gap-1 px-2 py-0.5 rounded-md border text-[10px] font-bold', getStatusMeta(getHistoryIntegrityLabel(item).status).badgeClass]">
                            {{ getHistoryIntegrityLabel(item).label }}
                          </span>
                        </td>
                        <td class="py-2.5 px-2.5 text-[11px] whitespace-nowrap">
                          {{ formatBackupBytes(item.fileSizeBytes ?? null) }}
                        </td>
                        <td class="py-2.5 px-2.5 text-[11px] text-slate-600 dark:text-slate-400">
                          {{ getHistoryFailureNote(item) }}
                        </td>
                        <td class="py-2.5 px-2.5 text-right">
                          <button
                            type="button"
                            data-testid="download-history-bundle-btn"
                            :disabled="isActionLoading || !canDownloadHistoryBundle(item)"
                            :title="canDownloadHistoryBundle(item)
                              ? 'Unduh bundle DR historis (.gmsbackup) untuk ID backup ini'
                              : 'Bundle riwayat tidak tersedia untuk backup gagal atau ID tidak sesuai format'"
                            @click="handleDownloadHistoryBundle(item)"
                            class="text-emerald-700 dark:text-emerald-400 hover:underline font-semibold text-[11px] disabled:text-slate-400 disabled:no-underline disabled:cursor-not-allowed"
                          >
                            Unduh Bundle Riwayat
                          </button>
                        </td>
                      </tr>
                    </tbody>
                  </table>
                </div>
              </div>
            </template>
          </div>

          <!-- TAB 2: SAFE RESTORE WORKFLOW (JSON Snapshot Only) -->
          <div v-else-if="activeTab === 'restore'" class="space-y-5">
            <div class="p-4 rounded-xl bg-amber-50 dark:bg-amber-950/30 text-amber-900 dark:text-amber-200 border border-amber-200 dark:border-amber-800 text-xs flex items-start gap-3">
              <span class="material-icons text-amber-600 dark:text-amber-400 text-xl shrink-0 mt-0.5">security</span>
              <div class="space-y-1">
                <div>
                  <strong class="font-bold">PROSEDUR RESTORE AMAN BERLAPIS:</strong> Pemulihan JSON membuat <em>Auto Pre-Restore Snapshot</em> terlebih dahulu sebelum memperbarui data. Tidak ada auto-restore otomatis.
                </div>
                <p class="text-[11px] opacity-90">
                  Formulir ini hanya mendukung snapshot resmi format <code>.json</code> (maks. 10 MB sesuai batas backend). Untuk pemulihan arsip binary <code>.dump</code> atau environment produksi, hubungi operator berwenang melalui prosedur restore resmi.
                </p>
              </div>
            </div>

            <!-- Step 1: File Drop Zone -->
            <div
              @dragover.prevent="isDragging = true"
              @dragleave.prevent="isDragging = false"
              @drop.prevent="handleFileDrop"
              :class="[
                'border-2 border-dashed rounded-2xl p-6 text-center transition-all cursor-pointer relative',
                isDragging
                  ? 'border-emerald-500 bg-emerald-50/50 dark:bg-emerald-950/20'
                  : selectedFile
                    ? 'border-emerald-400 bg-slate-50 dark:bg-slate-800/40'
                    : 'border-slate-300 dark:border-slate-700 hover:border-emerald-500 bg-slate-50/50 dark:bg-slate-800/20'
              ]"
              @click="openFilePicker"
            >
              <input ref="fileInput" type="file" accept=".json" class="hidden" :disabled="isRestoring || isRestoreCompleted" @change="handleFileSelect" />

              <div v-if="!selectedFile" class="space-y-2">
                <div class="w-12 h-12 rounded-xl bg-slate-100 dark:bg-slate-800 text-slate-500 dark:text-slate-400 flex items-center justify-center mx-auto">
                  <span class="material-icons text-2xl">upload_file</span>
                </div>
                <div class="text-xs font-bold text-slate-700 dark:text-slate-200">
                  Seret dan lepaskan file backup <code>.json</code> di sini, atau <span class="text-emerald-700 dark:text-emerald-400 underline">pilih file</span>
                </div>
                <p class="text-[10px] text-slate-500 dark:text-slate-400">Hanya Snapshot Backup Resmi GMS (.json, Maks. 10 MB)</p>
              </div>

              <div v-else class="flex items-center justify-between text-left gap-3">
                <div class="flex items-center gap-3 min-w-0">
                  <span class="material-icons text-emerald-600 text-3xl shrink-0">description</span>
                  <div class="min-w-0">
                    <div class="text-xs font-bold text-slate-900 dark:text-white truncate">{{ selectedFile.name }}</div>
                    <div class="text-[11px] text-slate-500 dark:text-slate-400">
                      {{ formatBackupBytes(selectedFile.size) }}
                      <span v-if="isReadingFile" class="ml-2 text-amber-700 dark:text-amber-400 font-semibold">Membaca file...</span>
                    </div>
                  </div>
                </div>
                <button type="button" :disabled="isRestoring || isRestoreCompleted" @click.stop="removeSelectedFile" class="text-xs font-semibold text-rose-600 hover:text-rose-800 p-2 shrink-0 disabled:text-slate-400 disabled:cursor-not-allowed">
                  Ganti File
                </button>
              </div>
            </div>

            <!-- Step 2: Parsed Metadata Preview -->
            <div v-if="parsedMetadata && !isReadingFile" class="p-4 rounded-xl bg-slate-50 dark:bg-slate-800/60 border border-slate-200 dark:border-slate-700 text-xs space-y-2">
              <div class="font-bold text-slate-900 dark:text-white flex flex-wrap items-center justify-between gap-2 border-b border-slate-200 dark:border-slate-700 pb-2">
                <span>Informasi Metadata Backup</span>
                <span
                  :class="[
                    'text-[10px] px-2 py-0.5 rounded-md border font-mono font-bold',
                    parsedMetadata.checksum
                      ? getStatusMeta('PENDING').badgeClass
                      : getStatusMeta('UNKNOWN').badgeClass
                  ]"
                >
                  {{ parsedMetadata.checksum ? 'Checksum tercatat (verifikasi di server)' : 'Checksum belum tersedia' }}
                </span>
              </div>
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-2 text-[11px] text-slate-600 dark:text-slate-300">
                <div>Dibuat oleh: <span class="font-semibold text-slate-900 dark:text-white">{{ parsedMetadata.createdBy?.name || parsedMetadata.createdBy?.email || 'Belum diketahui' }}</span></div>
                <div>Waktu (WIB): <span class="font-semibold text-slate-900 dark:text-white">{{ formatBackupTimestampWib(parsedMetadata.createdAt) }}</span></div>
                <div>Jumlah Record: <span class="font-semibold text-slate-900 dark:text-white">{{ typeof parsedMetadata.totalRecords === 'number' && Number.isFinite(parsedMetadata.totalRecords) && parsedMetadata.totalRecords >= 0 ? parsedMetadata.totalRecords + ' entri' : 'Belum diketahui' }}</span></div>
                <div class="truncate">Checksum: <span class="font-mono text-[10px] text-slate-500">{{ parsedMetadata.checksum ? String(parsedMetadata.checksum).substring(0, 16) + '...' : 'Belum tersedia' }}</span></div>
              </div>
            </div>

            <!-- Step 3: Pre-Restore Safety Checklists -->
            <div v-if="selectedFile && parsedMetadata && !isReadingFile" class="space-y-3 p-4 rounded-xl bg-slate-50/50 dark:bg-slate-800/30 border border-slate-200 dark:border-slate-700">
              <div class="text-xs font-bold text-slate-900 dark:text-white">Daftar Periksa Keselamatan:</div>
              <div class="space-y-2 text-xs text-slate-700 dark:text-slate-300">
                <label class="flex items-start gap-2.5 cursor-pointer">
                  <input type="checkbox" v-model="checklist1" class="mt-0.5 rounded text-emerald-600 focus:ring-emerald-500" />
                  <span>Saya memahami bahwa data aktif yang berjalan akan ditimpa dari file backup ini.</span>
                </label>
                <label class="flex items-start gap-2.5 cursor-pointer">
                  <input type="checkbox" v-model="checklist2" class="mt-0.5 rounded text-emerald-600 focus:ring-emerald-500" />
                  <span>Saya telah memastikan checksum file valid dan berasal dari sumber terpercaya.</span>
                </label>
              </div>
            </div>

            <!-- Step 4: Re-Authentication Password & RESTORE prompt -->
            <div v-if="checklist1 && checklist2 && !isReadingFile && parsedMetadata" class="space-y-3 pt-2">
              <div class="space-y-1">
                <label for="backup-restore-password" class="block text-xs font-bold text-slate-700 dark:text-slate-300">
                  Password Admin <span class="text-rose-600">*</span>
                </label>
                <input
                  id="backup-restore-password"
                  v-model="adminPasswordConfirm"
                  type="password"
                  autocomplete="current-password"
                  placeholder="Masukkan password admin Anda"
                  class="w-full px-3.5 py-2 rounded-xl text-xs bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 focus:outline-none focus:border-emerald-500 text-slate-900 dark:text-white"
                />
              </div>

              <div class="space-y-1">
                <label for="backup-restore-confirm" class="block text-xs font-bold text-slate-700 dark:text-slate-300">
                  Ketik <span class="font-mono text-rose-600 font-black">RESTORE</span> untuk konfirmasi akhir
                </label>
                <input
                  id="backup-restore-confirm"
                  v-model="safetyTextConfirm"
                  type="text"
                  placeholder="RESTORE"
                  class="w-full px-3.5 py-2 rounded-xl text-xs font-mono bg-slate-50 dark:bg-slate-800 border border-slate-200 dark:border-slate-700 focus:outline-none focus:border-emerald-500 text-slate-900 dark:text-white uppercase"
                />
              </div>

              <div class="pt-2 flex justify-end">
                <button
                  type="button"
                  data-testid="run-restore-btn"
                  @click="handleRestoreDatabase"
                  :disabled="!canSubmitRestore"
                  class="px-5 py-2.5 rounded-xl bg-rose-600 hover:bg-rose-500 active:bg-rose-700 text-white text-xs font-bold transition-all flex items-center gap-2 disabled:opacity-40 disabled:cursor-not-allowed"
                >
                  <span v-if="isRestoring" class="material-icons text-base animate-spin">refresh</span>
                  <span v-else class="material-icons text-base">restore</span>
                  {{ isRestoreCompleted ? 'Restore Selesai, Memuat Ulang...' : isRestoring ? 'Memulihkan Database...' : 'Jalankan Restore Database' }}
                </button>
              </div>
            </div>
          </div>
        </div>

        <!-- Footer -->
        <div class="px-4 sm:px-6 py-3.5 bg-slate-50/70 dark:bg-slate-800/40 border-t border-slate-100 dark:border-slate-800 flex justify-end shrink-0">
          <button
            type="button"
            :disabled="isRestoring && !isRestoreCompleted"
            @click="closeModal"
            class="px-4 py-2 rounded-xl text-xs font-bold text-slate-700 dark:text-slate-200 hover:bg-slate-200/70 dark:hover:bg-slate-700 transition-colors disabled:opacity-40 disabled:cursor-not-allowed"
          >
            {{ isRestoring && !isRestoreCompleted ? 'Restore Berjalan...' : 'Tutup' }}
          </button>
        </div>
      </div>
    </div>
  </Teleport>
</template>

<script>
import { reactive } from 'vue'
// Module-level reactive in-memory restore operation lock so close/reopen/remount can never start a second restore,
// while computed properties (canSubmitRestore) always react immediately on release/retry.
const restoreOpLock = reactive({
  inFlight: false,
  completedPendingReload: false,
  activeOpId: 0,
  nextOpId: 0,
  sessionKey: '',
  reloadTimer: null,
})

export function __resetRestoreOpLockForTests() {
  if (restoreOpLock.reloadTimer !== null) {
    clearTimeout(restoreOpLock.reloadTimer)
    restoreOpLock.reloadTimer = null
  }
  restoreOpLock.inFlight = false
  restoreOpLock.completedPendingReload = false
  restoreOpLock.activeOpId = 0
  restoreOpLock.sessionKey = ''
}
</script>

<script setup>
import { ref, computed, onMounted, watch, onBeforeUnmount } from 'vue'
import { getActivePinia } from 'pinia'
import settingsService from '../services/settingsService'
import { useAuthStore } from '../stores/authStore'
import {
  MAX_BUNDLE_VALIDATION_BYTES,
  MAX_RESTORE_JSON_FILE_BYTES,
  buildManualBackupFeedback,
  canDownloadHistoryBundle,
  createEmptyBackupStatus,
  estimateUtf8ByteLength,
  formatBackupBytes,
  formatBackupRecordCount,
  formatBackupTimestampWib,
  getBackupTypeLabel,
  getHistoryFailureNote,
  getHistoryIntegrityLabel,
  getStatusMeta,
  mapApiError,
  resolveBackupDashboardView,
  sanitizeBackupHistory,
  sanitizeDownloadFilename,
  validateBackupBundlePayload,
} from '../utils/backupStatus'

const props = defineProps({
  isOpen: {
    type: Boolean,
    default: false
  }
})

const emit = defineEmits(['close'])

const authStore = getActivePinia() ? useAuthStore() : null

const fileInput = ref(null)
const activeTab = ref('dashboard')
const isLoading = ref(false)
const isActionLoading = ref(false)
const isRestoring = ref(false)
const isRestoreCompleted = ref(false)
const isReadingFile = ref(false)
const isDragging = ref(false)
const selectedFile = ref(null)
const parsedFileRef = ref(null)
const parsedMetadata = ref(null)
const parsedFullBackup = ref(null)

const checklist1 = ref(false)
const checklist2 = ref(false)
const adminPasswordConfirm = ref('')
const safetyTextConfirm = ref('')

const systemStatus = ref(createEmptyBackupStatus())
const backupHistory = ref([])
const historyMeta = ref({ rejectedCount: 0, duplicateCount: 0, isCorruptPayload: false })
const historyLoadError = ref(null)
const monitoringDataProtection = ref(null)
const monitoringDataQuality = ref(null)
const monitoringOverallStatus = ref(null)
const monitoringState = ref('IDLE') // IDLE | OK | DISABLED | UNAUTHORIZED | FORBIDDEN | UNAVAILABLE
const monitoringNotice = ref('')
const loadError = ref(null)

const statusMessage = ref({
  type: '',
  text: ''
})

let activeRequestId = 0
let sessionGeneration = 0
let fileReadGeneration = 0
let activeFileReader = null

// Fail-closed: absence of authStore NEVER grants monitoring or destructive action permission.
const isAuthorizedAdminSession = () => {
  if (!authStore) return false
  return Boolean(authStore.isAuthenticated && authStore.isAdmin && authStore.token)
}

// Track user identity + role (NOT rotating access token) so silent token refresh
// for the same ADMIN user does not abort active reads or hang loading states.
const currentSessionKey = () => {
  if (!authStore) return ''
  return `${authStore.user?.id ?? ''}:${authStore.user?.role ?? ''}`
}

const isStillCurrentContext = (expectedSessionGen, expectedSessionKey) =>
  expectedSessionGen === sessionGeneration
  && props.isOpen
  && isAuthorizedAdminSession()
  && currentSessionKey() === expectedSessionKey

const canSubmitRestore = computed(() =>
  Boolean(
    !restoreOpLock.inFlight
    && !restoreOpLock.completedPendingReload
    && !isRestoring.value
    && !isRestoreCompleted.value
    && !isReadingFile.value
    && selectedFile.value
    && parsedFileRef.value === selectedFile.value
    && parsedMetadata.value
    && parsedFullBackup.value
    && checklist1.value
    && checklist2.value
    && adminPasswordConfirm.value.trim().length > 0
    && safetyTextConfirm.value.trim() === 'RESTORE'
    && isAuthorizedAdminSession(),
  ),
)

const view = computed(() =>
  resolveBackupDashboardView({
    legacyStatus: systemStatus.value,
    monitoringDataProtection: monitoringDataProtection.value,
    monitoringDataQuality: monitoringDataQuality.value,
    monitoringState: monitoringState.value,
    monitoringOverallStatus: monitoringOverallStatus.value,
    history: backupHistory.value,
    loadError: loadError.value,
  }),
)

const abortActiveFileReader = () => {
  fileReadGeneration += 1
  isReadingFile.value = false
  if (activeFileReader) {
    const reader = activeFileReader
    activeFileReader = null
    reader.onload = null
    reader.onerror = null
    reader.onabort = null
    try {
      if (reader.readyState === 1 && typeof reader.abort === 'function') {
        reader.abort()
      }
    } catch {
      // Ignore browser abort edge errors
    }
  }
}

const clearRestoreReloadTimer = () => {
  if (restoreOpLock.reloadTimer !== null) {
    clearTimeout(restoreOpLock.reloadTimer)
    restoreOpLock.reloadTimer = null
  }
}

const clearSensitiveRestoreState = () => {
  abortActiveFileReader()
  selectedFile.value = null
  parsedFileRef.value = null
  parsedMetadata.value = null
  parsedFullBackup.value = null
  checklist1.value = false
  checklist2.value = false
  adminPasswordConfirm.value = ''
  safetyTextConfirm.value = ''
  if (fileInput.value) {
    fileInput.value.value = ''
  }
}

const syncRestoreLockFlags = () => {
  const sameSession = !restoreOpLock.sessionKey || restoreOpLock.sessionKey === currentSessionKey()
  isRestoring.value = restoreOpLock.inFlight
  isRestoreCompleted.value = sameSession && restoreOpLock.completedPendingReload
}

const resetState = ({ sessionEnded = false } = {}) => {
  // Invalidate UI requests, file reads, and sensitive inputs.
  sessionGeneration += 1
  activeRequestId += 1
  clearSensitiveRestoreState()
  if (sessionEnded) {
    // Logout / identity switch / role revocation clears sensitive reload timers immediately.
    // Keep activeOpId/inFlight intact while the underlying HTTP POST is still pending so
    // only the owning Promise's finally() releases it and prevents a concurrent restore.
    clearRestoreReloadTimer()
    restoreOpLock.completedPendingReload = false
    if (!restoreOpLock.inFlight) {
      restoreOpLock.activeOpId = 0
      restoreOpLock.sessionKey = ''
    }
  }
  activeTab.value = 'dashboard'
  isLoading.value = false
  isActionLoading.value = false
  if (sessionEnded) {
    isRestoring.value = restoreOpLock.inFlight
    isRestoreCompleted.value = false
  } else {
    // Preserve active restore operation lock across ordinary close/reopen/remount.
    syncRestoreLockFlags()
  }
  isDragging.value = false
  systemStatus.value = createEmptyBackupStatus()
  backupHistory.value = []
  historyMeta.value = { rejectedCount: 0, duplicateCount: 0, isCorruptPayload: false }
  historyLoadError.value = null
  monitoringDataProtection.value = null
  monitoringDataQuality.value = null
  monitoringOverallStatus.value = null
  monitoringState.value = 'IDLE'
  monitoringNotice.value = ''
  loadError.value = null
  if (restoreOpLock.completedPendingReload && !sessionEnded) {
    statusMessage.value = {
      type: 'success',
      text: 'Restore telah selesai dan menunggu halaman dimuat ulang.',
    }
  } else if (restoreOpLock.inFlight && !sessionEnded) {
    statusMessage.value = {
      type: 'warning',
      text: 'Proses restore sedang berjalan di server. Tunggu hingga selesai sebelum menjalankan operasi baru.',
    }
  } else {
    statusMessage.value = { type: '', text: '' }
  }
}

const closeModal = () => {
  if (restoreOpLock.inFlight && restoreOpLock.sessionKey === currentSessionKey()) {
    statusMessage.value = {
      type: 'warning',
      text: 'Proses restore sedang berjalan. Tunggu hingga selesai sebelum menutup jendela.',
    }
    return
  }
  resetState()
  emit('close')
}

const openFilePicker = () => {
  if (restoreOpLock.inFlight || restoreOpLock.completedPendingReload || isRestoring.value || isRestoreCompleted.value) return
  if (fileInput.value) fileInput.value.click()
}

const triggerBlobDownload = (blobData, filename, mimeType) => {
  const blob = new Blob([blobData], { type: mimeType })
  const url = window.URL.createObjectURL(blob)
  const link = document.createElement('a')
  link.href = url
  link.setAttribute('download', filename)
  document.body.appendChild(link)
  link.click()
  document.body.removeChild(link)
  window.URL.revokeObjectURL(url)
}

const extractDispositionFilename = (headers, fallback) => {
  const disposition = headers?.['content-disposition']
  if (typeof disposition === 'string' && disposition.includes('filename=')) {
    const matches = /filename[^;=\n]*=((['"]).*?\2|[^;\n]*)/.exec(disposition)
    if (matches != null && matches[1]) {
      return sanitizeDownloadFilename(matches[1].replace(/['"]/g, ''), fallback)
    }
  }
  return fallback
}

const loadData = async () => {
  const requestId = ++activeRequestId
  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()

  isLoading.value = true
  loadError.value = null
  historyLoadError.value = null
  monitoringNotice.value = ''
  systemStatus.value = createEmptyBackupStatus()
  backupHistory.value = []
  historyMeta.value = { rejectedCount: 0, duplicateCount: 0, isCorruptPayload: false }
  monitoringDataProtection.value = null
  monitoringDataQuality.value = null
  monitoringOverallStatus.value = null
  monitoringState.value = 'IDLE'

  if (!isAuthorizedAdminSession()) {
    monitoringState.value = 'FORBIDDEN'
    monitoringNotice.value = 'Pemantauan kesehatan sistem memerlukan sesi ADMIN yang aktif.'
    loadError.value = {
      code: 'FORBIDDEN',
      message: 'Sesi ADMIN tidak aktif atau otorisasi tidak tersedia.',
    }
    isLoading.value = false
    return
  }

  const [statusRes, historyRes, monitoringRes] = await Promise.allSettled([
    settingsService.getBackupStatus(),
    settingsService.getBackupHistory(),
    settingsService.getSystemHealthSummary(),
  ])

  // Discard stale responses if superseded, modal closed, or session changed.
  if (requestId !== activeRequestId || !isStillCurrentContext(reqSessionGen, reqSessionKey)) {
    return
  }

  let statusFailed = null
  if (statusRes.status === 'fulfilled' && statusRes.value?.data && typeof statusRes.value.data === 'object' && !Array.isArray(statusRes.value.data)) {
    systemStatus.value = statusRes.value.data
  } else if (statusRes.status === 'rejected') {
    statusFailed = mapApiError(statusRes.reason, 'backup')
  } else {
    statusFailed = {
      code: 'UNAVAILABLE',
      message: 'Respons status backup tidak valid atau kosong.',
    }
  }

  if (historyRes.status === 'fulfilled') {
    const sanitized = sanitizeBackupHistory(historyRes.value?.data)
    backupHistory.value = sanitized.items
    historyMeta.value = {
      rejectedCount: sanitized.rejectedCount,
      duplicateCount: sanitized.duplicateCount,
      isCorruptPayload: sanitized.isCorruptPayload,
    }
  } else {
    // Keep history error strictly separate so a valid status response (e.g. CRITICAL) is never masked.
    historyLoadError.value = mapApiError(historyRes.reason, 'backup')
  }

  if (monitoringRes.status === 'fulfilled') {
    const summaryData = monitoringRes.value?.data
    const summaryMeta = monitoringRes.value?.meta
    if (summaryData?.dimensions?.dataProtection) {
      monitoringDataProtection.value = summaryData.dimensions.dataProtection
      monitoringDataQuality.value = summaryMeta?.dataQuality ?? null
      monitoringOverallStatus.value = summaryData.overallStatus ?? null
      monitoringState.value = 'OK'
    } else {
      monitoringState.value = 'UNAVAILABLE'
      monitoringNotice.value = 'Data dimensi perlindungan data dari layanan pemantauan belum tersedia.'
    }
  } else {
    const mapped = mapApiError(monitoringRes.reason, 'monitoring')
    monitoringState.value = mapped.code
    monitoringNotice.value = mapped.message
  }

  loadError.value = statusFailed
  isLoading.value = false
}

const handleTriggerBackup = async () => {
  if (!isAuthorizedAdminSession()) {
    statusMessage.value = {
      type: 'error',
      text: 'Sesi ADMIN tidak aktif. Silakan masuk kembali untuk menjalankan backup.',
    }
    return
  }

  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()
  isActionLoading.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const res = await settingsService.triggerBackup('MANUAL_EXPLICIT')
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    statusMessage.value = buildManualBackupFeedback(res?.data)
    await loadData()
  } catch (error) {
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    const isTimeout = error?.code === 'ECONNABORTED' || error?.code === 'ETIMEDOUT' || error?.message === 'timeout'
    statusMessage.value = {
      type: 'error',
      text: isTimeout
        ? 'Hasil pembuatan backup belum dapat dipastikan karena melewati batas waktu (timeout). Verifikasi riwayat backup terlebih dahulu sebelum mencoba kembali.'
        : error?.response?.status === 401
          ? 'Sesi autentikasi ditolak dan backup tidak dikirim ulang otomatis. Periksa riwayat backup di server sebelum mencoba kembali.'
          : error?.response?.status === 403
            ? mapApiError(error, 'backup').message
            : 'Gagal menjalankan backup database. Periksa log server atau coba lagi.',
    }
  } finally {
    if (reqSessionGen === sessionGeneration) {
      isActionLoading.value = false
    }
  }
}

const handleDownloadSnapshot = async () => {
  if (!isAuthorizedAdminSession()) {
    statusMessage.value = {
      type: 'error',
      text: 'Sesi ADMIN tidak aktif. Silakan masuk kembali untuk mengunduh snapshot.',
    }
    return
  }

  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()
  isActionLoading.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const response = await settingsService.downloadBackup()
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    const fallbackName = `GMS_Backup_${new Date().toISOString().replace(/[:.]/g, '-')}.json`
    const filename = extractDispositionFilename(response?.headers, fallbackName)
    triggerBlobDownload(response.data, filename, 'application/json')

    statusMessage.value = {
      type: 'success',
      text: 'Snapshot backup JSON terkini berhasil diunduh.',
    }
  } catch (error) {
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    statusMessage.value = {
      type: 'error',
      text: error?.response?.status === 401
        ? 'Sesi autentikasi ditolak dan permintaan snapshot tidak dikirim ulang otomatis. Masuk kembali lalu periksa status server.'
        : error?.response?.status === 403
          ? mapApiError(error, 'backup').message
          : 'Gagal mengunduh snapshot backup terkini.',
    }
  } finally {
    if (reqSessionGen === sessionGeneration) {
      isActionLoading.value = false
    }
  }
}

const handleDownloadHistoryBundle = async (item) => {
  if (!isAuthorizedAdminSession()) {
    statusMessage.value = {
      type: 'error',
      text: 'Sesi ADMIN tidak aktif. Silakan masuk kembali untuk mengunduh bundle riwayat.',
    }
    return
  }
  if (!canDownloadHistoryBundle(item)) {
    statusMessage.value = {
      type: 'warning',
      text: 'Bundle riwayat tidak tersedia untuk backup yang gagal atau memiliki ID tidak valid.',
    }
    return
  }

  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()
  isActionLoading.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const response = await settingsService.downloadBackupBundle(item.backupId)
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return

    const rawData = response?.data
    let bundleText = ''
    if (rawData instanceof Blob) {
      if (rawData.size > MAX_BUNDLE_VALIDATION_BYTES) {
        statusMessage.value = {
          type: 'error',
          text: 'Ukuran bundle riwayat melebihi batas validasi aman browser (25 MB). Gunakan prosedur operator berwenang.',
        }
        return
      }
      bundleText = await rawData.text()
      if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    } else if (typeof rawData === 'string') {
      bundleText = rawData
    } else if (rawData && typeof rawData === 'object') {
      bundleText = JSON.stringify(rawData)
    }

    const validation = validateBackupBundlePayload(bundleText, item.backupId)
    if (!validation.valid) {
      statusMessage.value = {
        type: 'error',
        text: validation.reason,
      }
      return
    }

    const fallbackName = `GMS_DR_Bundle_${item.backupId}.gmsbackup`
    const filename = extractDispositionFilename(response?.headers, fallbackName)
    triggerBlobDownload(bundleText, filename, 'application/json')

    statusMessage.value = {
      type: 'success',
      text: `Bundle riwayat DR untuk ${item.backupId} (.gmsbackup) lolos validasi struktur dasar dan berhasil diunduh. Verifikasi kriptografis HMAC tetap wajib dilakukan di sisi server/operator berwenang.`,
    }
  } catch (error) {
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    statusMessage.value = {
      type: 'error',
      text: error?.response?.status === 401 || error?.response?.status === 403
        ? mapApiError(error, 'backup').message
        : 'Gagal mengunduh bundle riwayat untuk ID backup tersebut.',
    }
  } finally {
    if (reqSessionGen === sessionGeneration) {
      isActionLoading.value = false
    }
  }
}

const handleFileSelect = (e) => {
  const file = e.target.files?.[0]
  if (file) processFile(file)
}

const handleFileDrop = (e) => {
  isDragging.value = false
  const file = e.dataTransfer?.files?.[0]
  if (file) processFile(file)
}

const removeSelectedFile = () => {
  if (restoreOpLock.inFlight || restoreOpLock.completedPendingReload || isRestoring.value || isRestoreCompleted.value) return
  clearSensitiveRestoreState()
}

const processFile = (file) => {
  if (restoreOpLock.inFlight || restoreOpLock.completedPendingReload || isRestoring.value || isRestoreCompleted.value) return
  // Koreksi 05: Immediately clear ALL prior file metadata, checklists, password, and confirm text.
  clearSensitiveRestoreState()
  statusMessage.value = { type: '', text: '' }

  const lowerName = typeof file?.name === 'string' ? file.name.toLowerCase() : ''
  if (lowerName.endsWith('.dump')) {
    statusMessage.value = {
      type: 'error',
      text: 'Formulir ini hanya mendukung snapshot resmi format .json. Untuk pemulihan file binary .dump, hubungi operator berwenang melalui prosedur restore resmi.',
    }
    return
  }
  if (!lowerName.endsWith('.json')) {
    statusMessage.value = {
      type: 'error',
      text: 'Format file tidak valid. Hanya file snapshot resmi GMS berformat .json yang diterima.',
    }
    return
  }
  if (typeof file.size !== 'number' || !Number.isFinite(file.size) || file.size <= 0) {
    statusMessage.value = {
      type: 'error',
      text: 'File backup kosong atau ukurannya tidak valid.',
    }
    return
  }
  if (file.size > MAX_RESTORE_JSON_FILE_BYTES) {
    statusMessage.value = {
      type: 'error',
      text: 'Ukuran file melebihi batas maksimum 10 MB sesuai batas permintaan backend.',
    }
    return
  }

  selectedFile.value = file
  isReadingFile.value = true

  const readGen = ++fileReadGeneration
  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()
  const reader = new FileReader()
  activeFileReader = reader

  reader.onload = (e) => {
    if (readGen !== fileReadGeneration || !isStillCurrentContext(reqSessionGen, reqSessionKey) || selectedFile.value !== file) {
      return
    }
    activeFileReader = null
    isReadingFile.value = false
    try {
      const json = JSON.parse(e.target.result)
      const hasValidMeta = json && typeof json === 'object' && !Array.isArray(json)
        && json.metadata && typeof json.metadata === 'object' && !Array.isArray(json.metadata)
        && json.metadata.system === 'GMS_GATE_MANAGEMENT_SYSTEM'
      const hasValidData = json?.data && typeof json.data === 'object' && !Array.isArray(json.data)
      if (!hasValidMeta || !hasValidData) {
        throw new Error('INVALID_GMS_BACKUP')
      }
      parsedMetadata.value = json.metadata
      parsedFullBackup.value = json
      parsedFileRef.value = file
    } catch {
      clearSensitiveRestoreState()
      statusMessage.value = {
        type: 'error',
        text: 'File JSON rusak atau bukan format snapshot backup resmi GMS.',
      }
    }
  }

  reader.onerror = () => {
    if (readGen !== fileReadGeneration || reqSessionGen !== sessionGeneration) return
    clearSensitiveRestoreState()
    statusMessage.value = {
      type: 'error',
      text: 'Gagal membaca file backup. Pilih ulang file JSON resmi GMS.',
    }
  }

  reader.onabort = () => {
    if (readGen === fileReadGeneration) {
      activeFileReader = null
      isReadingFile.value = false
    }
  }

  reader.readAsText(file)
}

const handleRestoreDatabase = async () => {
  // Prevent double-execution synchronously across clicks, reopens, and remounts.
  if (restoreOpLock.inFlight || restoreOpLock.completedPendingReload || isRestoring.value || isRestoreCompleted.value) {
    statusMessage.value = {
      type: 'warning',
      text: restoreOpLock.completedPendingReload || isRestoreCompleted.value
        ? 'Restore sudah selesai dan menunggu halaman dimuat ulang.'
        : 'Proses restore sebelumnya masih berjalan. Tunggu hingga selesai sebelum mencoba kembali.',
    }
    return
  }
  // Defense-in-depth validation (never rely on disabled button alone).
  if (!isAuthorizedAdminSession()) {
    statusMessage.value = {
      type: 'error',
      text: 'Sesi ADMIN tidak aktif. Proses restore dibatalkan.',
    }
    return
  }
  if (isReadingFile.value) {
    statusMessage.value = {
      type: 'warning',
      text: 'File backup masih dibaca. Tunggu hingga selesai sebelum menjalankan restore.',
    }
    return
  }
  if (
    !selectedFile.value
    || parsedFileRef.value !== selectedFile.value
    || !parsedMetadata.value
    || !parsedFullBackup.value
  ) {
    statusMessage.value = {
      type: 'error',
      text: 'File backup aktif belum tervalidasi atau tidak sesuai dengan payload yang dimuat.',
    }
    return
  }
  if (!checklist1.value || !checklist2.value) {
    statusMessage.value = {
      type: 'warning',
      text: 'Lengkapi seluruh daftar periksa keselamatan sebelum melanjutkan restore.',
    }
    return
  }
  if (!adminPasswordConfirm.value.trim()) {
    statusMessage.value = {
      type: 'warning',
      text: 'Masukkan password admin untuk mengonfirmasi restore.',
    }
    return
  }
  if (safetyTextConfirm.value.trim() !== 'RESTORE') {
    statusMessage.value = {
      type: 'warning',
      text: 'Ketik RESTORE secara tepat untuk konfirmasi akhir.',
    }
    return
  }

  // Validate actual UTF-8 request body size including backupData and adminPassword (never logged).
  let serializedByteLength = 0
  try {
    serializedByteLength = estimateUtf8ByteLength(
      JSON.stringify({
        backupData: parsedFullBackup.value,
        adminPassword: adminPasswordConfirm.value,
      }),
    )
  } catch {
    statusMessage.value = {
      type: 'error',
      text: 'Payload restore tidak dapat diserialisasi dengan aman.',
    }
    return
  }
  if (serializedByteLength > MAX_RESTORE_JSON_FILE_BYTES) {
    statusMessage.value = {
      type: 'error',
      text: 'Ukuran total permintaan restore (termasuk metadata dan konfirmasi) melebihi batas maksimum 10 MB backend.',
    }
    return
  }

  const reqSessionGen = sessionGeneration
  const reqSessionKey = currentSessionKey()
  const opId = ++restoreOpLock.nextOpId
  restoreOpLock.inFlight = true
  restoreOpLock.activeOpId = opId
  restoreOpLock.sessionKey = reqSessionKey
  isRestoring.value = true
  statusMessage.value = { type: '', text: '' }

  try {
    const res = await settingsService.restoreDatabase(
      parsedFullBackup.value,
      adminPasswordConfirm.value,
    )
    // Only act on UI if still in the exact same authorized session & modal open.
    const stillSameAdminSession = isAuthorizedAdminSession() && currentSessionKey() === reqSessionKey
    if (!stillSameAdminSession) return

    if (!res || res.success !== true || !res.data || typeof res.data !== 'object') {
      if (reqSessionGen === sessionGeneration && props.isOpen) {
        statusMessage.value = {
          type: 'error',
          text: 'Respons restore dari server tidak sesuai kontrak keberhasilan. Periksa status server sebelum mencoba lagi.',
        }
      }
      return
    }

    // Lock restore controls across close/reopen until reload completes, and clear sensitive inputs immediately.
    restoreOpLock.completedPendingReload = true
    isRestoreCompleted.value = true
    clearSensitiveRestoreState()
    if (props.isOpen) {
      statusMessage.value = {
        type: 'success',
        text: `Restore berhasil. ${typeof res.data.totalRecordsRestored === 'number' ? res.data.totalRecordsRestored + ' ' : ''}record dipulihkan. Halaman akan dimuat ulang.`,
      }
    }

    clearRestoreReloadTimer()
    restoreOpLock.reloadTimer = setTimeout(() => {
      restoreOpLock.reloadTimer = null
      if (!isAuthorizedAdminSession() || currentSessionKey() !== reqSessionKey) return
      restoreOpLock.inFlight = false
      if (props.isOpen) {
        resetState()
        emit('close')
      }
      window.location.reload()
    }, 2000)
  } catch (error) {
    if (!isStillCurrentContext(reqSessionGen, reqSessionKey)) return
    const isTimeout = error?.code === 'ECONNABORTED' || error?.code === 'ETIMEDOUT' || error?.message === 'timeout'
    statusMessage.value = {
      type: 'error',
      text: isTimeout
        ? 'Hasil restore belum dapat dipastikan karena melewati batas waktu (timeout). Verifikasi status database dan riwayat backup terlebih dahulu sebelum mencoba kembali.'
        : error?.response?.status === 401
          ? 'Sesi autentikasi ditolak dan operasi restore tidak dikirim ulang otomatis. Verifikasi status database dan riwayat backup sebelum mengulangi.'
          : error?.response?.status === 403
            ? mapApiError(error, 'backup').message
            : 'Gagal melakukan restore database. Periksa password, validitas file, atau kebijakan lingkungan server.',
    }
  } finally {
    // Only the owner of this operation may release the lock (old callbacks cannot unlock newer ops).
    if (restoreOpLock.activeOpId === opId) {
      restoreOpLock.inFlight = false
      restoreOpLock.activeOpId = 0
      if (!restoreOpLock.completedPendingReload) {
        restoreOpLock.sessionKey = ''
      }
    }
    if (!restoreOpLock.inFlight && !restoreOpLock.completedPendingReload) {
      isRestoring.value = false
    }
  }
}

watch(() => props.isOpen, (newVal) => {
  if (newVal) {
    resetState()
    loadData()
  } else {
    resetState()
  }
})

if (authStore) {
  watch(
    () => [authStore.isAuthenticated, authStore.token, authStore.user?.id, authStore.user?.role],
    ([isAuth, token, userId, role], prev) => {
      const changedIdentityOrRole = prev && (userId !== prev[2] || role !== prev[3])
      if (!isAuth || !token || role !== 'ADMIN' || changedIdentityOrRole) {
        resetState({ sessionEnded: true })
      }
      // Normal silent token refresh for the same authenticated ADMIN user preserves active state & FileReader.
    },
  )
}

onMounted(() => {
  if (props.isOpen) {
    resetState()
    loadData()
  }
})

onBeforeUnmount(() => {
  resetState()
})
</script>
