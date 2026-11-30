<template>
  <div class="space-y-6">
    <PageHeader title="Quality Control" subtitle="Quality Control Analysis" />
    <div class="grid grid-cols-1 lg:grid-cols-2 gap-6 items-start">
      <transition name="fade-slide" mode="out-in" appear>
        <div v-if="selectedTruck" :key="selectedTruck.id" class="space-y-5 w-full">
          <div class="ind-container p-6 relative overflow-hidden group">
            <div class="absolute inset-0 bg-gradient-to-br from-sky-50/50 to-transparent pointer-events-none opacity-50 group-hover:opacity-100 transition-opacity duration-500"></div>
            <div class="flex justify-between items-start mb-6 relative z-10">
              <div>
                <h2 class="text-[10px] font-black text-sky-500 uppercase tracking-[0.2em]">Active Operation</h2>
                <h3 class="text-xl font-black text-slate-800 tracking-tight mt-0.5">Truck Details</h3>
              </div>
              <div class="flex items-center gap-2">
                <ProcessTimerBadge 
                  v-if="selectedTruck.qcStartAt || selectedTruck.weighInAt" 
                  :start-time="selectedTruck.qcStartAt || selectedTruck.weighInAt" 
                  :end-time="selectedTruck.qcEndAt"
                  :sla-minutes="15"
                  label="QC Timer"
                />
                <StatusBadge :status="selectedTruck.status" :process-type="getProcessType(selectedTruck)" class="shadow-sm" />
              </div>
            </div>
            
            <div class="grid grid-cols-2 gap-3 relative z-10">
              <div class="col-span-2 bg-slate-100/90 p-3.5 rounded-xl border border-slate-200 shadow-2xs flex flex-col justify-between hover:-translate-y-0.5 hover:border-slate-300 transition-all duration-300">
                <div class="flex items-center justify-between mb-1.5">
                  <span class="text-[9px] font-black text-slate-500 uppercase tracking-[0.15em]">Plate Number</span>
                  <span v-if="selectedTruck.dailySequence" class="px-1.5 py-0.5 rounded text-[10px] font-black font-mono bg-[#E6F0FA] text-[#2A4A9F] border border-[#CCE0F5]">
                    #{{ String(selectedTruck.dailySequence).padStart(3, '0') }}
                  </span>
                </div>
                <span class="text-xl font-black truncate font-mono tracking-widest text-slate-900">{{ getPlateNumber(selectedTruck) }}</span>
              </div>
              
              <div class="bg-white/80 p-3.5 rounded-xl border border-slate-100 shadow-[0_2px_10px_rgba(0,0,0,0.02)] flex flex-col justify-between hover:-translate-y-0.5 transition-all duration-300 backdrop-blur-sm">
                <span class="text-[9px] font-black text-slate-600 uppercase tracking-[0.15em] mb-1.5">Driver</span>
                <span class="text-sm font-black text-slate-800 truncate">{{ selectedTruck.driverName }}</span>
              </div>
              
              <div class="bg-white/80 p-3.5 rounded-xl border border-slate-100 shadow-[0_2px_10px_rgba(0,0,0,0.02)] flex flex-col justify-between hover:-translate-y-0.5 transition-all duration-300 backdrop-blur-sm">
                <span class="text-[9px] font-black text-slate-600 uppercase tracking-[0.15em] mb-1.5">Process</span>
                <span class="text-sm font-black" :style="getProcessType(selectedTruck)==='GBB'?'color:#A0006D':getProcessType(selectedTruck)==='GBJ'?'color: #4A8BDF':'color: #4A8BDF'">{{ getProcessType(selectedTruck) }}</span>
              </div>
              
              <div class="col-span-2 flex justify-between items-center bg-white/80 p-3.5 rounded-xl border border-slate-100 shadow-[0_2px_10px_rgba(0,0,0,0.02)] backdrop-blur-sm">
                <span class="text-[9px] font-black text-slate-600 uppercase tracking-[0.15em]">Warehouse Out</span>
                <span class="text-sm font-black text-slate-800 font-mono">{{ formatTime(getWarehouseEnd(selectedTruck)) }}</span>
              </div>
              
              <div v-if="getQcVehicleStartAt(selectedTruck)" class="col-span-2 flex justify-between items-center bg-sky-50/80 p-3.5 rounded-xl border border-sky-100 shadow-[0_2px_10px_rgba(0,0,0,0.02)] backdrop-blur-sm mt-1">
                <span class="text-[9px] font-black text-sky-600 uppercase tracking-[0.15em]">QC Started At</span>
                <span class="text-sm font-black text-sky-800 font-mono">{{ formatTime(getQcVehicleStartAt(selectedTruck)) }}</span>
              </div>
            </div>
            <div class="mt-5"><button @click="showDetailsModal = true" class="w-full flex items-center justify-center space-x-2 py-2.5 rounded-xl text-xs font-black uppercase tracking-widest" style="color: #4A8BDF;background:rgba(74,139,223,0.05);border:1px solid rgba(74,139,223,0.15)"><span class="material-icons text-[16px]">visibility</span><span>View Full Analysis</span></button></div>
            <div class="mt-6 pt-5" style="border-top:1px solid #F1F5F9"><StepTimeline :current-step="selectedTruck.status" :process-type="getProcessType(selectedTruck)" /></div>

            <div class="mt-6 space-y-5">
              <!-- Stage 1: QC Vehicle / GSP PA Analysis / Sampling Awal -->
              <div v-if="selectedTruck.status === 'QC_VEHICLE_PENDING' || selectedTruck.status === 'QC_VEHICLE_IN_PROGRESS'" class="space-y-4">
                <button @click="openQcStage1Modal(selectedTruck)" class="w-full py-4 rounded-2xl font-black text-white flex items-center justify-center space-x-2 transition-all shadow-lg hover:shadow-xl hover:-translate-y-1"
                  :style="getProcessType(selectedTruck) === 'GBJ' ? 'background:linear-gradient(135deg,#4A8BDF,#3A6ABF);' : getProcessType(selectedTruck) === 'GSP' ? 'background:linear-gradient(135deg,#0F766E,#115E59);' : 'background:linear-gradient(135deg,#800057,#A0006D);'"
                  id="btn-start-qc-action">
                  <span v-if="isProcessing" class="material-icons text-xl animate-spin">autorenew</span>
                  <span v-else class="material-icons text-xl">{{ getProcessType(selectedTruck) === 'GBJ' ? 'fact_check' : 'biotech' }}</span>
                  <span class="text-base tracking-wide">{{ isProcessing ? 'Starting QC...' : (getProcessType(selectedTruck) === 'GBJ' ? '📋 Input QC Vehicle Checklist (GBJ)' : getProcessType(selectedTruck) === 'GSP' ? '🧪 Lab PA Analysis (Pre-Unloading)' : '🧪 Enter Initial QC Sampling (Pre-Unloading)') }}</span>
                </button>
              </div>

              <!-- GSP PA Retest Mode (Coal & Chemical) -->
              <div v-else-if="selectedTruck.status === 'QC_RETEST_REQUIRED'" class="space-y-4">
                <button @click="openGspPaModal(selectedTruck, 2)" class="w-full py-4 rounded-2xl font-black text-white flex items-center justify-center space-x-2 transition-all shadow-lg hover:shadow-xl hover:-translate-y-1"
                  style="background:linear-gradient(135deg,#F97316,#C2410C);"
                  id="btn-start-coal-retest">
                  <span v-if="isProcessing" class="material-icons text-xl animate-spin">autorenew</span>
                  <span v-else class="material-icons text-xl">refresh</span>
                  <span class="text-base tracking-wide">{{ isProfileCoal(selectedTruck) ? '🔄 Perform Coal PA Retest (Round 2)' : (isProfilePac(selectedTruck) ? '🔄 Perform PAC PA Retest (Round 2)' : '🔄 Perform Rapid Klen PA Retest (Round 2)') }}</span>
                </button>
              </div>

              <!-- QC Passed (Ready for Downstream Unloading) -->
              <div v-else-if="selectedTruck.status === 'QC_VEHICLE_PASSED'" class="p-5 rounded-2xl bg-emerald-50 border border-emerald-200 text-center space-y-2 shadow-sm" id="card-qc-passed">
                <div class="flex items-center justify-center gap-2 text-emerald-800 font-black text-sm">
                  <span class="material-icons text-xl text-emerald-600">check_circle</span>
                  <span>QC Complete: Cargo Passed (PASSED)</span>
                </div>
                <p class="text-xs text-emerald-700 font-medium">QC inspection has been approved. Vehicle is ready to proceed with unloading at the warehouse / GSP.</p>
              </div>

              <!-- QC Rejected (Process Stopped) -->
              <div v-else-if="selectedTruck.status === 'QC_VEHICLE_REJECTED'" class="p-5 rounded-2xl bg-rose-50 border border-rose-200 text-center space-y-2 shadow-sm" id="card-qc-rejected">
                <div class="flex items-center justify-center gap-2 text-rose-800 font-black text-sm">
                  <span class="material-icons text-xl text-rose-600">cancel</span>
                  <span>Cargo Rejected (QC REJECTED)</span>
                </div>
                <p class="text-xs text-rose-700 font-medium">Quality evaluation did not meet operational reference standards. Process halted and cargo rejected.</p>
              </div>

              <!-- GSP Waiting Disposition Notice -->
              <div v-else-if="selectedTruck.status === 'WAITING_GSP_DISPOSITION'" class="p-5 rounded-2xl bg-amber-50 border border-amber-200 text-center space-y-2 shadow-sm" id="card-gsp-waiting">
                <div class="flex items-center justify-center gap-2 text-amber-800 font-black text-sm">
                  <span class="material-icons text-xl text-amber-600">gavel</span>
                  <span>Awaiting GSP Warehouse Disposition</span>
                </div>
                <p class="text-xs text-amber-700 font-medium">Out-of-specification (OOS) quality result is awaiting an operational receiving decision by GSP Warehouse.</p>
              </div>

              <!-- GSP Waiting Utility Disposition (Legacy Read-Only Notice) -->
              <div v-else-if="selectedTruck.status === 'WAITING_UTILITY_DISPOSITION'" class="p-5 rounded-2xl bg-amber-50 border border-amber-200 text-center space-y-2 shadow-sm" id="card-utility-legacy">
                <div class="flex items-center justify-center gap-2 text-amber-800 font-black text-sm">
                  <span class="material-icons text-xl text-amber-600">history</span>
                  <span>Historical Status: Awaiting Disposition (Legacy)</span>
                </div>
                <p class="text-xs text-amber-700 font-medium">Utility Disposition flow is disabled in the current active GSP workflow.</p>
              </div>

              <!-- Stage 3: QC Analisis Mutu Lengkap (Post-Unloading) for GBB -->
              <div v-else-if="(selectedTruck.status === 'INCOMING_CHECK_PENDING' || selectedTruck.status === 'INCOMING_CHECK_IN_PROGRESS') && getProcessType(selectedTruck) === 'GBB'" class="space-y-4">
                <button @click="openGbbModal(selectedTruck)" class="w-full py-4 rounded-2xl font-black text-white flex items-center justify-center space-x-2 transition-all shadow-lg hover:shadow-xl hover:-translate-y-1"
                  style="background:linear-gradient(135deg,#10B981,#064e3b);">
                  <span v-if="isProcessing" class="material-icons text-xl animate-spin">autorenew</span>
                  <span v-else class="material-icons text-xl">science</span><span class="text-base tracking-wide">{{ isProcessing ? 'Starting QC Lab...' : '🔬 Enter Complete QC Lab Analysis (Post-Unloading)' }}</span>
                </button>
              </div>
            </div>
          </div>
        </div>
        <div v-else :key="'empty'" class="ind-container flex items-center justify-center p-12 min-h-[400px] w-full" style="border:1px dashed rgba(74,139,223,0.15)">
          <div class="text-center space-y-3">
            <div class="w-16 h-16 mx-auto rounded-2xl flex items-center justify-center animate-gentle-float" style="background:linear-gradient(135deg,rgba(59,130,246,0.06),rgba(74,139,223,0.03));border:1px solid rgba(59,130,246,0.1)"><span class="material-icons text-slate-600 text-3xl">fact_check</span></div>
            <p class="text-slate-700 font-bold text-sm">Select a truck from the queue to start verification</p>
          </div>
        </div>
      </transition>

      <!-- Queue -->
      <div class="lg:col-span-1">
        <div class="flex flex-col h-[600px] ind-container overflow-hidden bg-slate-50 bg-opacity-40 backdrop-blur-xl border-slate-200 border-opacity-50 shadow-[0_20px_50px_rgba(0,0,0,0.05)] relative">
          <!-- Glossy Overlay -->
          <div class="absolute inset-0 bg-gradient-to-tr from-white/5 to-white/20 pointer-events-none"></div>
          
          <div class="px-8 py-6 bg-white/60 backdrop-blur-md border-b border-slate-100 flex flex-col gap-5 z-10 relative">
            <div class="flex items-center space-x-4">
              <div class="w-12 h-12 rounded-2xl bg-[#E6F0FA] flex items-center justify-center border border-[#CCE0F5] shadow-inner group cursor-help">
                <span class="material-icons text-[#4A8BDF] group-hover:scale-125 transition-transform duration-500">fact_check</span>
              </div>
              <div>
                <h2 class="text-xl font-black text-slate-800 tracking-tight">QC Queue</h2>
                <div class="flex items-center mt-0.5 space-x-2">
                  <span class="text-[10px] font-black text-slate-500 uppercase tracking-widest">Real-time Activity Tracker</span>
                  <span class="w-1 h-1 rounded-full bg-slate-300"></span>
                  <span class="text-[10px] font-bold text-[#A0006D] uppercase">{{ new Date().toLocaleDateString('en-GB', { day:'numeric', month:'short' }) }}</span>
                </div>
              </div>
            </div>
            <div class="flex items-center gap-3">
              <!-- Search (Left) -->
              <div class="relative group flex-1">
                <input v-model="searchQuery" type="text" placeholder="Search Truck ID" class="w-full h-10 pl-10 pr-10 bg-white/80 backdrop-blur-sm border border-slate-200 rounded-xl text-[11px] font-bold text-slate-700 outline-none focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 transition-all shadow-sm group-hover:border-slate-300">
                <span class="material-icons absolute left-3 top-1/2 -translate-y-1/2 text-slate-400 text-[18px] group-focus-within:text-[#4A8BDF] transition-colors">search</span>
                <button v-if="searchQuery" @click="searchQuery = ''" class="absolute right-3 top-1/2 -translate-y-1/2 text-slate-400 hover:text-[#EF4444] transition-colors">
                  <span class="material-icons text-[16px]">close</span>
                </button>
              </div>
              <div class="relative group shrink-0">
                <select v-model="selectedWarehouse" class="h-10 pl-4 pr-10 bg-white/80 backdrop-blur-sm border border-slate-200 rounded-xl text-[11px] font-bold text-slate-700 outline-none focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 transition-all shadow-sm appearance-none cursor-pointer group-hover:border-slate-300">
                  <option value="ALL">All Warehouses</option>
                  <option value="GBB">Raw Material Warehouse (GBB)</option>
                  <option value="GBJ">Finished Goods Warehouse (GBJ)</option>
                  <option value="GSP">Sparepart Warehouse (GSP)</option>
                </select>
                <span class="material-icons absolute right-3 top-1/2 -translate-y-1/2 text-slate-400 pointer-events-none text-[16px] group-focus-within:text-[#4A8BDF] transition-colors">filter_list</span>
              </div>
              <!-- Pending Counter (Far Right) -->
              <div class="flex items-center space-x-2.5 h-10 px-4 rounded-xl bg-white/80 backdrop-blur-sm shadow-[0_2px_15px_rgba(0,0,0,0.03)] border border-slate-100 shrink-0 hover:shadow-md transition-all duration-300">
                <div class="relative">
                  <span class="block w-2.5 h-2.5 rounded-full bg-[#4A8BDF]"></span>
                  <span class="absolute inset-0 rounded-full bg-[#4A8BDF] animate-ping opacity-40"></span>
                </div>
                <span class="text-[11px] font-black text-slate-700 tracking-[0.1em] uppercase whitespace-nowrap">{{ filteredQcTrucks.length }} PENDING</span>
              </div>
            </div>
          </div>
          
          <div class="flex-1 overflow-y-auto p-6 space-y-5 hide-scrollbar relative">
            <div class="absolute inset-0 pointer-events-none opacity-[0.03]" style="background-image: linear-gradient(#4A8BDF 1px, transparent 1px), linear-gradient(90deg, #4A8BDF 1px, transparent 1px); background-size: 30px 30px;"></div>
            
            <transition-group name="list" tag="div" class="relative z-10 space-y-3">
              <div v-for="(truck, i) in paginatedQcTrucks" :key="truck.id"
                @click="selectTruck(truck)"
                :data-testid="'truck-card-' + truck.id"
                class="group relative bg-white/70 backdrop-blur-md p-5 rounded-[2rem] cursor-pointer transition-all duration-500 border border-white shadow-[0_4px_20px_rgba(0,0,0,0.02)] overflow-hidden"
                :class="selectedTruck?.id === truck.id ? 'border-[#4A8BDF] shadow-[0_15px_40px_rgba(74,139,223,0.15)] -translate-y-1.5 bg-white/90' : 'hover:border-[#4A8BDF] hover:border-opacity-40 hover:shadow-[0_15px_40px_rgba(74,139,223,0.12)] hover:-translate-y-1.5'"
              >
                <div class="absolute left-0 top-3 bottom-3 w-1 rounded-r-full transition-all duration-300 bg-sky-500"
                  :style="{ opacity: selectedTruck?.id === truck.id ? '1' : '0.5' }"></div>
                
                <div class="flex justify-between items-start pl-3">
                  <div>
                    <div class="text-[10px] font-black text-slate-600 uppercase tracking-widest mb-1 flex items-center space-x-1.5">
                      <span>Process Type</span>
                      <span v-if="truck.dailySequence" class="px-1.5 py-0.2 rounded text-[9px] font-black font-mono bg-[#E6F0FA] text-[#2A4A9F] border border-[#CCE0F5]">
                        #{{ String(truck.dailySequence).padStart(3, '0') }}
                      </span>
                    </div>
                    <div class="text-base font-black text-slate-900 font-mono tracking-tight">{{ getPlateNumber(truck) }}</div>
                  </div>
                  <div class="px-2.5 py-1 rounded-lg text-[10px] font-black tracking-widest bg-slate-100 text-slate-600 font-mono border border-slate-200"
                    :style="getProcessType(truck)==='GBB'?'color:#A0006D':getProcessType(truck)==='GBJ'?'color: #4A8BDF':'color: #4A8BDF'">
                    {{ getProcessType(truck) }}
                  </div>
                </div>
                
                <div class="mt-4 flex justify-between items-end pl-3">
                  <div class="flex items-center space-x-2">
                    <span class="px-2.5 py-1 rounded-lg text-[10px] font-black uppercase tracking-widest"
                      :class="(truck.status === 'QC_VEHICLE_PENDING' || truck.status === 'INCOMING_CHECK_PENDING') ? 'bg-sky-50 text-sky-600 border border-sky-200' : 'bg-slate-50 text-slate-700 border border-slate-200'">
                      {{ getStepLabel(truck) }}
                    </span>
                    <ProcessTimerBadge 
                      v-if="truck.qcStartAt || truck.weighInAt" 
                      :start-time="truck.qcStartAt || truck.weighInAt" 
                      :end-time="truck.qcEndAt"
                      :sla-minutes="15"
                      :compact="true"
                    />
                  </div>
                  <button class="relative overflow-hidden px-4 py-1.5 rounded-lg text-[10px] font-black uppercase tracking-widest transition-all duration-300"
                    :class="selectedTruck?.id === truck.id ? 'bg-sky-500 text-[#4A8BDF] shadow-[0_4px_12px_rgba(14,165,233,0.4)]' : 'bg-slate-100 text-slate-600 group-hover:bg-sky-50 group-hover:text-sky-600'">
                    {{ selectedTruck?.id === truck.id ? 'Selected' : 'Select' }}
                  </button>
                </div>
              </div>
              
              <div v-if="filteredQcTrucks.length === 0" key="empty" class="flex flex-col items-center justify-center py-28 relative z-10">
                <div class="relative mb-6">
                  <div class="w-24 h-24 rounded-3xl bg-slate-50 flex items-center justify-center animate-gentle-float border border-slate-100">
                    <span class="material-icons text-slate-300 text-5xl">cloud_queue</span>
                  </div>
                  <div class="absolute -right-2 -bottom-2 w-10 h-10 rounded-2xl bg-[#E6F0FA] flex items-center justify-center animate-pulse">
                    <span class="material-icons text-[#4A8BDF] text-xl">radar</span>
                  </div>
                </div>
                <p class="text-base font-black text-slate-400 tracking-[0.3em] uppercase">No pending trucks</p>
                <p class="text-xs font-bold text-slate-400 mt-2 italic">Scanning for incoming trucks...</p>
              </div>
            </transition-group>
          </div>
          <div class="relative z-20 bg-white/50 backdrop-blur-md" v-if="filteredQcTrucks.length > 0">
            <Pagination :current-page="currentPage" :total-items="filteredQcTrucks.length" @update:current-page="currentPage = $event" />
          </div>
        </div>
      </div>
    </div>
    <TruckDetailsModal :is-open="showDetailsModal" :truck="selectedTruck" @close="showDetailsModal = false" />
    
    <!-- GBB Verification Modal -->
    <teleport to="body">
    <div v-if="showVerificationModal" class="fixed inset-0 z-[9999] flex items-center justify-center p-4 sm:p-6"
      style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);">
      <div class="absolute inset-0" @click="showVerificationModal = false"></div>
      
      <div class="bg-white rounded-3xl shadow-2xl w-[95vw] sm:max-w-2xl mx-auto relative z-10 overflow-hidden flex flex-col max-h-[95vh] sm:max-h-[90vh]">
        <!-- Header -->
        <div class="bg-gradient-to-r from-[#EFF6FF] to-[#EEF2FF] px-6 py-5 border-b border-[#BFDBFE] flex justify-between items-center shrink-0">
          <div class="flex items-center space-x-3">
            <div class="w-10 h-10 rounded-xl bg-white flex items-center justify-center shadow-sm border border-[#BFDBFE]">
              <span class="material-icons text-[#4A8BDF]">science</span>
            </div>
            <div>
              <h3 class="text-lg font-black text-slate-900 tracking-tight">Quality Analysis</h3>
              <p class="text-xs font-bold text-[#3A6ABF] tracking-wider uppercase">{{ selectedTruck?.plateNumber }}</p>
            </div>
          </div>
          <button @click="showVerificationModal = false" class="w-8 h-8 rounded-full bg-white/50 hover:bg-white flex items-center justify-center text-slate-500 hover:text-slate-800 transition-colors">
            <span class="material-icons text-xl">close</span>
          </button>
        </div>
        
        <!-- Body -->
        <div class="p-6 overflow-y-auto hide-scrollbar flex-1 space-y-5">
          <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Odor *</label>
              <div class="relative">
                <select v-model="qcForm.bau" class="w-full h-12 pl-4 pr-10 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none appearance-none cursor-pointer border border-slate-200 focus:border-[#4A8BDF] transition-colors">
                  <option value="" disabled>Select Odor Status</option><option value="Normal">Normal</option><option value="Abnormal">Abnormal</option>
                </select>
                <span class="material-icons absolute right-3 top-1/2 -translate-y-1/2 text-[#4A8BDF] pointer-events-none text-lg">expand_more</span>
              </div>
            </div>
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Color *</label>
              <div class="relative">
                <select v-model="qcForm.warna" class="w-full h-12 pl-4 pr-10 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none appearance-none cursor-pointer border border-slate-200 focus:border-[#4A8BDF] transition-colors">
                  <option value="" disabled>Select Color Status</option><option value="Normal">Normal</option><option value="Abnormal">Abnormal</option>
                </select>
                <span class="material-icons absolute right-3 top-1/2 -translate-y-1/2 text-[#4A8BDF] pointer-events-none text-lg">expand_more</span>
              </div>
            </div>
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Moisture Content *</label>
              <div class="relative">
                <input v-model.number="qcForm.kadarAir" type="number" min="0" max="100" step="0.01" class="w-full h-12 pl-4 pr-8 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none border border-slate-200 focus:border-[#4A8BDF] transition-colors" placeholder="11.65">
                <span class="absolute right-4 top-1/2 -translate-y-1/2 text-slate-400 font-black select-none">%</span>
              </div>
            </div>
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Total FM *</label>
              <div class="relative">
                <input v-model.number="qcForm.totalFM" type="number" min="0" max="100" step="0.01" class="w-full h-12 pl-4 pr-8 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none border border-slate-200 focus:border-[#4A8BDF] transition-colors" placeholder="0.56">
                <span class="absolute right-4 top-1/2 -translate-y-1/2 text-slate-400 font-black select-none">%</span>
              </div>
            </div>
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Good Beans *</label>
              <div class="relative">
                <input v-model.number="qcForm.bijiOK" type="number" min="0" max="100" step="0.01" class="w-full h-12 pl-4 pr-8 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none border border-slate-200 focus:border-[#4A8BDF] transition-colors" placeholder="89.37">
                <span class="absolute right-4 top-1/2 -translate-y-1/2 text-slate-400 font-black select-none">%</span>
              </div>
            </div>
            <div class="space-y-1.5">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider">Status *</label>
              <div class="relative">
                <select v-model="qcForm.status" class="w-full h-12 pl-4 pr-10 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-bold text-slate-800 outline-none appearance-none cursor-pointer border border-slate-200 focus:border-[#4A8BDF] transition-colors">
                  <option value="" disabled>Select Final Status</option><option value="ACCEPTED">ACCEPTED</option><option value="ACCEPTED (Note)">ACCEPTED (Note)</option><option value="REJECTED">REJECTED</option>
                </select>
                <span class="material-icons absolute right-3 top-1/2 -translate-y-1/2 text-[#4A8BDF] pointer-events-none text-lg">expand_more</span>
              </div>
            </div>
            
            <!-- PIC Form -->
            <div class="space-y-1.5 md:col-span-2 mt-2 pt-4 border-t border-slate-100">
              <label class="text-[10px] font-black text-slate-500 uppercase tracking-wider flex items-center space-x-1">
                <span class="material-icons text-[14px]">verified_user</span>
                <span>PIC / Verifier</span>
              </label>
              <div class="relative">
                <input v-model="qcForm.pic" type="text" readonly class="w-full h-12 pl-10 pr-4 bg-slate-100 rounded-xl text-sm font-bold text-slate-700 outline-none border border-slate-200 select-none cursor-not-allowed">
                <span class="material-icons absolute left-3 top-1/2 -translate-y-1/2 text-slate-400 pointer-events-none text-lg">badge</span>
              </div>
              <p class="text-[9px] font-bold text-slate-400 mt-1">* PIC is automatically filled with the currently logged-in QC account.</p>
            </div>
            
            <div class="space-y-1.5 md:col-span-2">
              <label class="text-[10px] font-black text-slate-700 uppercase tracking-wider flex items-center justify-between">
                <span>Notes / Concession Reason</span>
                <span v-if="qcForm.status === 'ACCEPTED (Note)' || qcForm.status === 'REJECTED'" class="text-red-500 font-bold">* Required for Approve with Note & Reject</span>
              </label>
              <textarea v-model="qcForm.note" class="w-full p-4 bg-slate-50 hover:bg-white focus:bg-white rounded-xl text-sm font-medium text-slate-800 outline-none resize-none h-24 border border-slate-200 focus:border-[#4A8BDF] transition-colors placeholder:font-normal placeholder:text-slate-400" placeholder="Enter notes or reason for deviation / rejection..."></textarea>
            </div>
          </div>
        </div>
        
        <!-- 3-Way Industrial Decision Bar -->
        <div class="p-5 border-t border-slate-100 bg-slate-50/80 flex flex-col sm:flex-row items-center gap-3 shrink-0">
          <button @click="verifyIncomingDecision(selectedTruck, 'REJECT')" :disabled="isProcessing" 
            class="flex-1 w-full py-3.5 px-4 rounded-xl font-black text-white bg-rose-600 hover:bg-rose-700 active:scale-95 flex items-center justify-center space-x-2 transition-all shadow-xs hover:shadow-md cursor-pointer disabled:opacity-50">
            <span class="material-icons text-lg">cancel</span>
            <span class="text-xs sm:text-sm tracking-wide uppercase">REJECT</span>
          </button>
          
          <button @click="verifyIncomingDecision(selectedTruck, 'APPROVE_NOTE')" :disabled="isProcessing" 
            class="flex-1 w-full py-3.5 px-4 rounded-xl font-black text-white bg-amber-500 hover:bg-amber-600 active:scale-95 flex items-center justify-center space-x-2 transition-all shadow-xs hover:shadow-md cursor-pointer disabled:opacity-50">
            <span class="material-icons text-lg">warning</span>
            <span class="text-xs sm:text-sm tracking-wide uppercase">APPROVE WITH NOTE</span>
          </button>
          
          <button @click="verifyIncomingDecision(selectedTruck, 'APPROVE_CLEAN')" :disabled="isProcessing" 
            class="flex-1 w-full py-3.5 px-4 rounded-xl font-black text-white bg-emerald-600 hover:bg-emerald-700 active:scale-95 flex items-center justify-center space-x-2 transition-all shadow-xs hover:shadow-md cursor-pointer disabled:opacity-50">
            <span class="material-icons text-lg">verified</span>
            <span class="text-xs sm:text-sm tracking-wide uppercase">APPROVE</span>
          </button>
        </div>
      </div>
    </div>
    </teleport>

    <!-- Sampling Awal QC Modal (Pre-Unloading GBB/GSP) -->
    <teleport to="body">
      <transition name="modal">
        <div v-if="showSamplingModal" class="fixed inset-0 z-[9998] flex items-center justify-center p-4 sm:p-6" style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);" @click.self="showSamplingModal = false">
          <div class="relative w-[95vw] sm:max-w-xl mx-auto flex flex-col rounded-3xl shadow-2xl overflow-hidden bg-white">
            <!-- Header -->
            <div class="px-8 py-5 flex justify-between items-center bg-slate-50 border-b border-slate-100 sticky top-0 z-10 shrink-0">
              <div class="flex items-center space-x-3">
                <div class="w-10 h-10 rounded-xl flex items-center justify-center bg-[#E6F0FA] border border-[#CCE0F5]">
                  <span class="material-icons text-[#3A6ABF] text-xl">biotech</span>
                </div>
                <div>
                  <h3 class="text-base font-black text-slate-800 tracking-tight">Initial QC Sampling Form</h3>
                  <p class="text-[10px] font-bold text-slate-500 uppercase tracking-widest mt-0.5">Pre-Unloading Sampling GBB/GSP</p>
                </div>
              </div>
              <button @click="showSamplingModal = false" class="w-8 h-8 rounded-full flex items-center justify-center transition-all hover:bg-slate-200 text-slate-500">
                <span class="material-icons text-lg">close</span>
              </button>
            </div>
            <!-- Body -->
            <div class="p-6 space-y-5 bg-[#FAFBFF]">
              <div class="grid grid-cols-1 sm:grid-cols-2 gap-5">
                <div class="space-y-2">
                  <label class="text-[10px] font-bold text-slate-500 uppercase tracking-wider">Visual Physical Sample *</label>
                  <select v-model="samplingForm.visual" class="w-full h-11 px-3.5 bg-white border border-slate-200 rounded-xl text-sm font-semibold text-slate-700 shadow-sm outline-none focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 transition-all">
                    <option value="Normal">Normal / Meets Specifications</option>
                    <option value="Abnormal">Abnormal / Non-Compliant</option>
                  </select>
                </div>
                <div class="space-y-2">
                  <label class="text-[10px] font-bold text-slate-500 uppercase tracking-wider">Initial Sample Odor *</label>
                  <select v-model="samplingForm.odor" class="w-full h-11 px-3.5 bg-white border border-slate-200 rounded-xl text-sm font-semibold text-slate-700 shadow-sm outline-none focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 transition-all">
                    <option value="Normal">Normal / Characteristic</option>
                    <option value="Abnormal">Abnormal / Musty / Rancid</option>
                  </select>
                </div>
              </div>
              <div class="space-y-2">
                <label class="flex items-center justify-between">
                  <span class="text-[10px] font-bold text-slate-500 uppercase tracking-wider">Estimated Moisture Content (%) *</span>
                  <span v-if="samplingForm.moistureEst === null || samplingForm.moistureEst === ''" class="text-rose-500 font-bold text-[9px] uppercase tracking-widest bg-rose-50 px-2 py-0.5 rounded-full border border-rose-100">* Required</span>
                </label>
                <div class="relative">
                  <input v-model.number="samplingForm.moistureEst" type="number" step="0.1" placeholder="Example: 12.5" class="w-full h-11 pl-4 pr-10 bg-white border border-slate-200 focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 rounded-xl text-sm font-semibold text-slate-700 shadow-sm outline-none transition-all placeholder:text-slate-400 placeholder:font-medium" />
                  <div class="absolute right-3 top-1/2 -translate-y-1/2 flex items-center justify-center text-slate-400 font-black select-none pointer-events-none w-5 h-5 bg-slate-50 rounded text-xs border border-slate-100">%</div>
                </div>
              </div>
              <div class="space-y-2">
                <label class="text-[10px] font-bold text-slate-500 uppercase tracking-wider">Initial Sampling Notes</label>
                <textarea v-model="samplingForm.note" rows="3" placeholder="Enter initial physical sampling notes prior to unloading..." class="w-full p-4 bg-white border border-slate-200 focus:border-[#4A8BDF] focus:ring-4 focus:ring-[#4A8BDF]/10 rounded-xl text-sm font-medium text-slate-700 shadow-sm outline-none resize-none transition-all placeholder:text-slate-400"></textarea>
              </div>
            </div>
            <!-- Footer -->
            <div class="p-6 bg-white border-t border-slate-100 flex items-center justify-end space-x-3">
              <button @click="submitSamplingAwal(selectedTruck, false)" :disabled="isProcessing" 
                class="px-5 py-2.5 rounded-xl font-bold text-rose-600 bg-rose-50 hover:bg-rose-100 border border-rose-100 active:scale-[0.98] flex items-center justify-center space-x-2 transition-all cursor-pointer disabled:opacity-50">
                <span class="material-icons text-sm">cancel</span>
                <span class="text-xs sm:text-sm tracking-wide">Reject</span>
              </button>
              
              <button @click="submitSamplingAwal(selectedTruck, true)" :disabled="isProcessing || !isSamplingValid" 
                class="px-6 py-2.5 rounded-xl font-bold text-white flex items-center justify-center space-x-2 transition-all active:scale-[0.98] cursor-pointer disabled:opacity-50 disabled:cursor-not-allowed shadow-sm"
                :class="!isSamplingValid ? 'bg-slate-300' : 'bg-[#3A6ABF] hover:bg-[#2e549c] hover:shadow-md border border-[#3A6ABF]'">
                <span class="material-icons text-sm">verified</span>
                <span class="text-xs sm:text-sm tracking-wide">Approve Sampling</span>
              </button>
            </div>
          </div>
        </div>
      </transition>
    </teleport>

    <!-- GBJ Inspection Modal (Vehicle Checklist) -->
    <teleport to="body">
      <transition name="modal">
        <div v-if="showChecklistModal" class="fixed inset-0 z-[9998] flex items-center justify-center p-4 sm:p-6" style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);" @click.self="showChecklistModal = false">
          <div class="absolute inset-0 bg-slate-900/60 backdrop-blur-md pointer-events-none"></div>
          <div class="relative w-[95vw] sm:max-w-3xl mx-auto max-h-[95vh] sm:max-h-[90vh] flex flex-col rounded-3xl shadow-2xl overflow-hidden" style="background:white;">
            <!-- Header -->
            <div class="px-8 py-5 flex justify-between items-center bg-slate-50 border-b border-slate-100 sticky top-0 z-10 shrink-0">
              <div class="flex items-center space-x-3">
                <div class="w-10 h-10 rounded-xl flex items-center justify-center bg-blue-100/50 border border-blue-200">
                  <span class="material-icons text-[#4A8BDF] text-xl">fact_check</span>
                </div>
                <div>
                  <h3 class="text-base font-black text-slate-800 tracking-tight">Vehicle Checklist</h3>
                  <p class="text-[10px] font-bold text-slate-500 uppercase tracking-widest mt-0.5">Pre-loading Inspection</p>
                </div>
              </div>
              <div class="flex items-center space-x-4">
                <div class="flex flex-col items-end">
                  <span class="text-[10px] font-black" :class="isChecklistComplete ? 'text-[#3A6ABF]' : 'text-slate-500'">
                    {{ checklistDoneCount }}/{{ vehicleChecklist.length }} Done
                  </span>
                  <div class="w-24 h-1.5 rounded-full bg-slate-200 overflow-hidden mt-1">
                    <div class="h-full rounded-full transition-all duration-500 ease-out bg-[#4A8BDF]"
                      :style="{ width: (checklistDoneCount / vehicleChecklist.length * 100) + '%' }"></div>
                  </div>
                </div>
                <button @click="showChecklistModal = false" class="w-8 h-8 rounded-full flex items-center justify-center transition-all hover:bg-slate-200 text-slate-500">
                  <span class="material-icons text-lg">close</span>
                </button>
              </div>
            </div>
            
            <!-- Body -->
            <div class="p-6 overflow-y-auto flex-1 custom-scrollbar" style="background:#FAFBFF;">
              <div class="rounded-2xl overflow-hidden border border-slate-200 shadow-sm bg-white">
                <div v-for="(item, index) in vehicleChecklist" :key="index" class="p-4 transition-colors hover:bg-slate-50" :style="index < vehicleChecklist.length - 1 ? 'border-bottom:1px solid #E2E8F0' : ''">
                  <div class="flex items-start justify-between">
                    <div class="text-[13px] leading-tight font-bold text-slate-700 w-2/3 mt-1">{{ index + 1 }}. {{ item }}</div>
                    <div class="flex space-x-2 shrink-0">
                      <button @click="checklistStates[index].status = 'ok'; checklistStates[index].photo = null"
                        class="px-4 py-1.5 rounded-lg text-xs font-black transition-all"
                        :class="checklistStates[index]?.status === 'ok' ? 'bg-[#4A8BDF] text-white shadow-md' : 'bg-slate-100 text-slate-500 hover:bg-slate-200'">OK</button>
                      <button @click="checklistStates[index].status = 'not_ok'"
                        class="px-4 py-1.5 rounded-lg text-xs font-black transition-all"
                        :class="checklistStates[index]?.status === 'not_ok' ? 'bg-red-500 text-white shadow-md' : 'bg-slate-100 text-slate-500 hover:bg-slate-200'">NOT OK</button>
                    </div>
                  </div>
                  <transition name="fade">
                    <div v-if="checklistStates[index]?.status === 'not_ok'" class="mt-4 p-4 rounded-xl flex flex-col sm:flex-row sm:items-center justify-between gap-3 bg-red-50 border border-red-100">
                      <div class="flex items-center space-x-2 text-red-600">
                        <span class="material-icons text-sm">photo_camera</span>
                        <span class="text-[10px] font-black uppercase tracking-wider">Photo Attachment Required</span>
                      </div>
                      <div class="flex items-center bg-white p-2 rounded-lg border border-red-200 shadow-sm w-full sm:w-auto">
                        <input type="file" @change="handlePhotoUpload($event, index)" class="text-[10px] file:mr-3 file:py-1 file:px-3 file:rounded-full file:border-0 file:text-[10px] file:font-bold file:bg-red-50 file:text-red-700 hover:file:bg-red-100" accept="image/*" />
                        <span v-if="checklistStates[index].photo" class="text-[10px] text-emerald-600 font-black ml-2 whitespace-nowrap">✓ OK</span>
                      </div>
                    </div>
                  </transition>
                </div>
              </div>
            </div>

            <!-- Footer -->
            <div class="px-8 py-5 border-t border-slate-100 bg-white shrink-0">
              <!-- State 1: Incomplete -->
              <div v-if="!isChecklistComplete" class="flex flex-col items-center justify-center p-3 rounded-xl bg-slate-100 border border-slate-200 text-slate-400">
                <span class="material-icons text-xl mb-1 animate-pulse">lock</span>
                <span class="text-[11px] font-black uppercase tracking-widest">Complete {{ checklistRemaining }} Checklist Items</span>
                <p class="text-[9px] font-bold mt-1 text-center">All items must be answered OK or NOT OK + photo attachment to proceed.</p>
              </div>

              <!-- State 2: Complete + All OK -->
              <div v-else-if="!gbjEvaluation.hasNotOk" class="space-y-3">
                <div class="flex items-center space-x-2 px-3 py-2 rounded-xl bg-emerald-50 border border-emerald-200 text-emerald-700 text-xs font-bold">
                  <span class="material-icons text-base text-emerald-600">check_circle</span>
                  <span>5 / 5 CHECKLIST COMPLETE &bull; NO DEVIATION FOUND</span>
                </div>
                <button @click="submitGbjChecklist('NORMAL_PASS')" :disabled="isProcessing" class="w-full flex justify-center items-center py-4 rounded-xl space-x-2 transition-all hover:shadow-[0_8px_25px_rgba(16,185,129,0.3)] active:scale-[0.98] cursor-pointer" style="background:linear-gradient(135deg,#10B981,#059669);color:white;">
                  <span v-if="isProcessing" class="material-icons text-lg animate-spin">autorenew</span>
                  <span class="text-sm font-black uppercase tracking-widest text-white">{{ isProcessing ? 'PROCESSING...' : 'Accept & Pass Verification' }}</span>
                  <span v-if="!isProcessing" class="material-icons text-lg animate-bounce-right">arrow_forward</span>
                </button>
              </div>

              <!-- State 3: Complete + Conditional NOT OK only -->
              <div v-else-if="gbjEvaluation.canApproveWithDeviation" class="space-y-3">
                <div class="p-3 rounded-xl bg-amber-50 border border-amber-200 text-amber-800 space-y-1.5">
                  <div class="flex items-center space-x-2 font-black text-xs text-amber-700">
                    <span class="material-icons text-base text-amber-600">warning</span>
                    <span>{{ gbjEvaluation.notOkItems.length }} DEVIATION FOUND (CONDITIONAL)</span>
                  </div>
                  <div v-for="item in gbjEvaluation.notOkItems" :key="item.index" class="text-[11px] font-semibold text-amber-900 flex items-center justify-between pl-6">
                    <span>{{ item.index + 1 }}. {{ item.label }}</span>
                    <span class="text-[10px] font-bold px-2 py-0.5 rounded bg-amber-200/70 text-amber-800">📷 Evidence attached</span>
                  </div>
                </div>
                <div class="grid grid-cols-1 sm:grid-cols-2 gap-3">
                  <button @click="submitGbjChecklist('REJECTED')" :disabled="isProcessing" class="flex justify-center items-center py-3.5 px-4 rounded-xl space-x-2 transition-all hover:shadow-[0_8px_25px_rgba(239,68,68,0.3)] active:scale-[0.98] cursor-pointer" style="background:linear-gradient(135deg,#EF4444,#B91C1C);color:white;">
                    <span v-if="isProcessing" class="material-icons text-base animate-spin">autorenew</span>
                    <span class="text-xs font-black uppercase tracking-wider text-white">Reject Vehicle</span>
                    <span v-if="!isProcessing" class="material-icons text-base">cancel</span>
                  </button>
                  <button @click="submitGbjChecklist('APPROVED_WITH_DEVIATION')" :disabled="isProcessing" class="flex justify-center items-center py-3.5 px-4 rounded-xl space-x-2 transition-all hover:shadow-[0_8px_25px_rgba(245,158,11,0.3)] active:scale-[0.98] cursor-pointer" style="background:linear-gradient(135deg,#F59E0B,#D97706);color:white;">
                    <span v-if="isProcessing" class="material-icons text-base animate-spin">autorenew</span>
                    <span class="text-xs font-black uppercase tracking-wider text-white">Approve With Deviation</span>
                    <span v-if="!isProcessing" class="material-icons text-base">verified</span>
                  </button>
                </div>
              </div>

              <!-- State 4: Complete + Critical NOT OK -->
              <div v-else class="space-y-3">
                <div class="p-3 rounded-xl bg-red-50 border border-red-200 text-red-800 space-y-1.5">
                  <div class="flex items-center space-x-2 font-black text-xs text-red-700">
                    <span class="material-icons text-base text-red-600">block</span>
                    <span>⛔ CRITICAL NON-CONFORMITY DETECTED</span>
                  </div>
                  <div v-for="item in gbjEvaluation.notOkItems.filter(i => i.severity === 'CRITICAL')" :key="item.index" class="text-[11px] font-semibold text-red-900 flex items-center justify-between pl-6">
                    <span>{{ item.index + 1 }}. {{ item.label }}</span>
                    <span class="text-[10px] font-black px-2 py-0.5 rounded bg-red-200 text-red-800 uppercase">CRITICAL</span>
                  </div>
                  <p class="text-[10px] font-bold text-red-600 pl-6 pt-1">Vehicle cannot be approved. Hard rejection required.</p>
                </div>
                <button @click="submitGbjChecklist('REJECTED')" :disabled="isProcessing" class="w-full flex justify-center items-center py-4 rounded-xl space-x-2 transition-all hover:shadow-[0_8px_25px_rgba(239,68,68,0.3)] active:scale-[0.98] cursor-pointer" style="background:linear-gradient(135deg,#EF4444,#B91C1C);color:white;">
                  <span v-if="isProcessing" class="material-icons text-lg animate-spin">autorenew</span>
                  <span class="text-sm font-black uppercase tracking-widest text-white">{{ isProcessing ? 'PROCESSING...' : 'Submit QC Rejection' }}</span>
                  <span v-if="!isProcessing" class="material-icons text-lg">cancel</span>
                </button>
              </div>
            </div>
          </div>
        </div>
      </transition>
    </teleport>

    <!-- Deviation Reason Modal -->
    <teleport to="body">
      <transition name="modal">
        <div v-if="showDeviationModal" class="fixed inset-0 z-[9999] flex items-center justify-center p-4 sm:p-6" style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);" @click.self="showDeviationModal = false">
          <div class="relative w-[95vw] sm:max-w-lg mx-auto flex flex-col rounded-3xl shadow-2xl overflow-hidden bg-white">
            <div class="px-6 py-4 flex justify-between items-center bg-amber-50 border-b border-amber-100">
              <div class="flex items-center space-x-2.5">
                <div class="w-8 h-8 rounded-lg flex items-center justify-center bg-amber-100 text-amber-700">
                  <span class="material-icons text-lg">warning</span>
                </div>
                <div>
                  <h3 class="text-sm font-black text-slate-800 tracking-tight">Approve With Deviation</h3>
                  <p class="text-[10px] font-bold text-amber-700 uppercase tracking-wider">QC Vehicle GBJ</p>
                </div>
              </div>
              <button @click="showDeviationModal = false" class="w-7 h-7 rounded-full flex items-center justify-center transition-all hover:bg-amber-100 text-slate-500">
                <span class="material-icons text-base">close</span>
              </button>
            </div>
            
            <div class="p-6 space-y-4">
              <!-- Summary of Findings -->
              <div class="p-3.5 rounded-xl bg-slate-50 border border-slate-200 space-y-2">
                <span class="text-[11px] font-black text-slate-600 uppercase tracking-wider">Non-Conformity Findings ({{ gbjEvaluation.notOkItems.length }} items):</span>
                <div v-for="item in gbjEvaluation.notOkItems" :key="item.index" class="text-xs text-slate-700 pl-3 border-l-2 border-amber-400">
                  <p class="font-bold">{{ item.index + 1 }}. {{ item.label }}</p>
                  <div class="flex items-center space-x-2 mt-0.5">
                    <span class="text-[10px] font-bold text-amber-700 bg-amber-100 px-1.5 py-0.5 rounded">Severity: {{ item.severity }}</span>
                    <span class="text-[10px] text-emerald-600 font-bold">✓ Photo proof attached</span>
                  </div>
                </div>
              </div>

              <!-- Reason Input -->
              <div class="space-y-1.5">
                <label class="text-xs font-black text-slate-700 flex justify-between items-center">
                  <span>Reason for Conditional Vehicle Acceptance (Concession) *</span>
                  <span class="text-[10px] font-bold" :class="deviationReason.trim().length >= 10 ? 'text-emerald-600' : 'text-slate-400'">
                    {{ deviationReason.trim().length }}/10 min char
                  </span>
                </label>
                <textarea
                  v-model="deviationReason"
                  rows="3"
                  class="w-full px-3.5 py-2.5 rounded-xl border text-xs font-medium text-slate-700 placeholder-slate-400 focus:outline-none focus:ring-2 focus:ring-amber-500/20 focus:border-amber-500 transition-all custom-scrollbar resize-none"
                  :class="deviationReason.trim().length > 0 && deviationReason.trim().length < 10 ? 'border-red-300 bg-red-50/30' : 'border-slate-200 bg-white'"
                  placeholder="Explain the justification for accepting the vehicle despite deviation findings (e.g., dirty area cleaned on-site and covered with a new clean tarp)..."
                ></textarea>
                <p v-if="deviationReason.trim().length > 0 && deviationReason.trim().length < 10" class="text-[10px] text-red-500 font-bold">
                  Deviation reason must be at least 10 characters.
                </p>
              </div>
            </div>

            <!-- Footer -->
            <div class="px-6 py-4 border-t border-slate-100 bg-slate-50 flex items-center justify-end space-x-3">
              <button @click="showDeviationModal = false" :disabled="isProcessing" class="px-4 py-2 rounded-xl text-xs font-bold text-slate-600 hover:bg-slate-200 transition-all">
                Cancel
              </button>
              <button @click="confirmDeviation" :disabled="isProcessing || deviationReason.trim().length < 10"
                class="px-5 py-2.5 rounded-xl text-xs font-black text-white flex items-center space-x-2 transition-all shadow-sm active:scale-[0.98] disabled:opacity-50 disabled:cursor-not-allowed"
                style="background:linear-gradient(135deg,#F59E0B,#D97706);">
                <span v-if="isProcessing" class="material-icons text-sm animate-spin">autorenew</span>
                <span class="material-icons text-sm" v-else>verified</span>
                <span>{{ isProcessing ? 'Processing...' : 'Confirm Approve With Deviation' }}</span>
              </button>
            </div>
          </div>
        </div>
      </transition>
    </teleport>

    <!-- GSP PA Analysis Modal -->
    <teleport to="body">
      <div v-if="showGspPaModal" class="fixed inset-0 z-[9999] flex items-center justify-center p-4 sm:p-6"
        style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);">
        <div class="absolute inset-0" @click="showGspPaModal = false"></div>
        <div class="bg-white rounded-3xl shadow-2xl w-[95vw] sm:max-w-2xl mx-auto relative z-10 overflow-hidden flex flex-col max-h-[95vh] sm:max-h-[90vh]">
          <!-- Header -->
          <div class="bg-gradient-to-r from-slate-50 to-[#E6F0FA]/50 px-6 py-5 border-b border-slate-200 flex justify-between items-center shrink-0">
            <div class="flex items-center space-x-3">
              <div class="w-10 h-10 rounded-xl bg-slate-900 text-white flex items-center justify-center shadow-sm">
                <span class="material-icons">science</span>
              </div>
              <div>
                <h3 class="text-base font-black text-slate-800 tracking-tight">Product Assurance (PA) Analysis</h3>
                <p class="text-xs font-bold text-slate-500 uppercase">{{ getPlateNumber(selectedTruck) }} • {{ selectedTruck?.cargoSubType }}</p>
              </div>
            </div>
            <button @click="showGspPaModal = false" class="w-8 h-8 rounded-full bg-white hover:bg-slate-100 flex items-center justify-center text-slate-500 hover:text-slate-800 transition-colors">
              <span class="material-icons text-xl">close</span>
            </button>
          </div>
          <!-- Body -->
          <div class="p-6 overflow-y-auto hide-scrollbar flex-1">
            <CoalAnalysisForm
              v-if="isProfileCoal(selectedTruck)"
              :transaction="selectedTruck"
              :test-round="gspTestRound"
              :is-submitting="isProcessing"
              @submit="handleGspPaSubmit"
            />
            <ChemicalPacForm
              v-else-if="isProfilePac(selectedTruck)"
              :transaction="selectedTruck"
              :test-round="gspTestRound"
              :is-submitting="isProcessing"
              @submit="handleGspPaSubmit"
            />
            <ChemicalRapidKlenForm
              v-else-if="isProfileRapidKlen(selectedTruck)"
              :transaction="selectedTruck"
              :test-round="gspTestRound"
              :is-submitting="isProcessing"
              @submit="handleGspPaSubmit"
            />
            <div v-else-if="isProfileExempt(selectedTruck)" class="p-8 text-center text-emerald-700 bg-emerald-50 rounded-2xl border border-emerald-200">
              <span class="material-icons text-3xl mb-2 text-emerald-600">verified</span>
              <p class="font-black text-sm">This product has PA EXEMPT status (Exempt from Laboratory PA Analysis).</p>
              <p class="text-xs text-emerald-600 mt-1">Does not require a QC Laboratory analysis form.</p>
            </div>
            <div v-else class="p-8 text-center text-slate-500">
              <p class="font-bold">The analysis form for this product has not been configured yet.</p>
            </div>
          </div>
        </div>
      </div>
    </teleport>

  </div>
</template>

<script setup>
import { formatPlantTime } from '../utils/displayTime'
import { ref, computed, watch } from 'vue'
import { useRouter } from 'vue-router'
import { useTruckStore } from '../stores/truckStore'
import { useAuthStore } from '../stores/authStore'
import { useQcStore } from '../stores/qcStore'
import { useToast } from '../composables/useToast'
import { useConfirm } from '../composables/useConfirm'
import StatusBadge from '../components/StatusBadge.vue'
import ProcessTimerBadge from '../components/ProcessTimerBadge.vue'
import PageHeader from '../components/PageHeader.vue'
import StepTimeline from '../components/StepTimeline.vue'
import TruckDetailsModal from '../components/TruckDetailsModal.vue'
import Pagination from '../components/Pagination.vue'
import CoalAnalysisForm from '../components/qc/CoalAnalysisForm.vue'
import ChemicalPacForm from '../components/qc/ChemicalPacForm.vue'
import ChemicalRapidKlenForm from '../components/qc/ChemicalRapidKlenForm.vue'
import { useUnsavedWarning } from '../composables/useUnsavedWarning'
import { useTransactionDeepLink } from '../composables/useTransactionDeepLink'
import api from '../services/api'
import { getErrorMessage } from '../utils/errorMessage'
import {
  GBJ_VEHICLE_CHECKLIST,
  getQcStage1Mode,
  evaluateGbjChecklist,
  buildGbjQcPayload
} from '../utils/gbjQcFlow'

// GSP Product Profile Router (Section 22)
// Primary Router: selectedTruck.gspAnalysisProfile
const isProfileCoal = (truck) => {
  if (truck?.gspAnalysisProfile) {
    return truck.gspAnalysisProfile === 'COAL_PA'
  }
  // LEGACY COMPATIBILITY FALLBACK: for historical transactions where gspAnalysisProfile == null
  return isBatubaraLegacy(truck)
}

const isProfilePac = (truck) => {
  if (truck?.gspAnalysisProfile) {
    return truck.gspAnalysisProfile === 'PAC_PA'
  }
  // LEGACY COMPATIBILITY FALLBACK: for historical transactions where gspAnalysisProfile == null
  return isPacLegacy(truck)
}

const isProfileRapidKlen = (truck) => {
  if (truck?.gspAnalysisProfile) {
    return truck.gspAnalysisProfile === 'RAPID_KLEN_PA'
  }
  // LEGACY COMPATIBILITY FALLBACK: for historical transactions where gspAnalysisProfile == null
  return isRapidKlenLegacy(truck)
}

const isProfileExempt = (truck) => {
  return truck?.gspAnalysisProfile === 'PA_EXEMPT'
}

// LEGACY COMPATIBILITY FALLBACK: string-based matching for historical records
const isBatubaraLegacy = (truck) => {
  const sub = (truck?.cargoSubType || '').toLowerCase()
  const cat = (truck?.cargoType || '').toLowerCase()
  return sub.includes('batubara') || cat.includes('coal')
}
const isPacLegacy = (truck) => {
  const sub = (truck?.cargoSubType || '').toUpperCase()
  return sub.includes('PAC') || sub.includes('POLYCOR') || sub.includes('IPAC')
}
const isRapidKlenLegacy = (truck) => {
  const sub = (truck?.cargoSubType || '').toUpperCase()
  return sub.includes('RAPID') || sub.includes('PRO-CIP') || sub.includes('CIP')
}

// Aliases for backward compatibility
const isBatubara = isProfileCoal
const isPac = isProfilePac
const isRapidKlen = isProfileRapidKlen

// Safety Helpers at the top
const getPlateNumber = (truck) => {
  if (!truck) return '-'
  return truck.plateNumber || truck.vehicle?.plateNumber || truck.licensePlate || '-'
}

const getVendor = (truck) => {
  if (!truck) return '-'
  return truck.vendorName || truck.vendor || truck.vehicle?.companyName || truck.companyName || truck.cargo?.supplierOrCustomer || '-'
}

const getProcessType = (truck) => {
  if (!truck) return '-'
  return truck.processType || truck.destination?.warehouseCode || truck.warehouseCode || truck.destination || '-'
}

const getStepLabel = (truck) => {
  if (!truck) return '-'
  let step = truck.step || truck.status || '-'
  const pType = getProcessType(truck)
  if ((pType === 'GBB' || pType === 'GSP') && String(step).startsWith('QC_VEHICLE')) {
    step = String(step).replace('QC_VEHICLE', 'QC_SAMPLING')
  }
  return String(step).replace(/_/g, ' ').toUpperCase()
}

const getEntryTimestamp = (truck) => {
  if (!truck) return null
  return truck.timestamps?.entry || truck.timestamps?.gateInAt || truck.gateInAt || truck.createdAt || null
}

const getWarehouseStart = (truck) => {
  if (!truck) return null
  return truck.timestamps?.warehouseStartAt || truck.timestamps?.warehouse_start || truck.warehouseStartAt || null
}

const getWarehouseEnd = (truck) => {
  if (!truck) return null
  return truck.timestamps?.warehouseEndAt || truck.timestamps?.warehouse_end || truck.warehouseEndAt || null
}

const getQcVehicleStartAt = (truck) => {
  if (!truck) return null
  return truck.timestamps?.qcVehicleStartAt || null
}

const truckStore = useTruckStore()
const authStore = useAuthStore()

const qcStore = useQcStore()
const toast = useToast()
const { confirm } = useConfirm()

const showQcErrorToast = (prefix, error) => {
  const detail = error?.gmsMessage || getErrorMessage(error)
  toast.error(detail ? `${prefix}: ${detail}` : prefix, 6000)
}

const getInvalidPercentLabels = (fields) =>
  fields
    .filter(({ value }) => value !== null && value !== undefined && value !== '')
    .filter(({ value }) => {
      const num = Number(value)
      return !Number.isFinite(num) || num < 0 || num > 100
    })
    .map(({ label, value }) => `${label} (${value}%)`)
const selectedTruck = ref(null)
const showDetailsModal = ref(false)
const showVerificationModal = ref(false)
const currentPage = ref(1)
const searchQuery = ref('')
const selectedWarehouse = ref('ALL')
const qcForm = ref({ bau: '', warna: '', kadarAir: null, totalFM: null, bijiOK: null, status: '', note: '', pic: authStore.user?.name || 'QC Admin' })
const isProcessing = ref(false)

const selectTruck = (truck) => {
  selectedTruck.value = truck
}

const qcTrucks = computed(() => {
  return truckStore.trucks.filter(t => {
    // QC Vehicle / QC Sampling (Stage 1)
    if (t.status === 'QC_VEHICLE_PENDING' || t.status === 'QC_VEHICLE_IN_PROGRESS') {
      return true
    }
    // GSP Retest or Waiting GSP / Utility Disposition
    if (t.status === 'QC_RETEST_REQUIRED' || t.status === 'WAITING_GSP_DISPOSITION' || t.status === 'WAITING_UTILITY_DISPOSITION') {
      return true
    }
    // QC Lab Analysis (Stage 3) for GBB and GSP
    if (t.status === 'INCOMING_CHECK_PENDING' || t.status === 'INCOMING_CHECK_IN_PROGRESS') {
      return true
    }
    return false
  })
})

const filteredQcTrucks = computed(() => {
  let list = qcTrucks.value
  
  if (selectedWarehouse.value !== 'ALL') {
    list = list.filter(t => getProcessType(t) === selectedWarehouse.value)
  }
  
  const keyword = searchQuery.value.toLowerCase().trim()
  if (keyword) {
    list = list.filter(t => 
      getPlateNumber(t).toLowerCase().includes(keyword) ||
      (t.id && String(t.id).toLowerCase().includes(keyword))
    )
  }
  
  return list
})

const totalPages = computed(() => Math.ceil(filteredQcTrucks.value.length / 10) || 1)

const paginatedQcTrucks = computed(() => {
  const start = (currentPage.value - 1) * 10
  const end = start + 10
  return filteredQcTrucks.value.slice(start, end)
})

watch(filteredQcTrucks, () => {
  if (currentPage.value > totalPages.value) {
    currentPage.value = 1
  }
})
watch(searchQuery, () => { currentPage.value = 1 })
watch(selectedWarehouse, () => { currentPage.value = 1 })

const showSamplingModal = ref(false)
const samplingForm = ref({ visual: 'Normal', odor: 'Normal', moistureEst: null, note: '' })

const isSamplingValid = computed(() => {
  return samplingForm.value.visual && 
         samplingForm.value.odor && 
         samplingForm.value.moistureEst !== null && 
         samplingForm.value.moistureEst !== '' && 
         !isNaN(Number(samplingForm.value.moistureEst))
})

const showChecklistModal = ref(false)
const checklistStates = ref([])
const vehicleChecklist = GBJ_VEHICLE_CHECKLIST

const showDeviationModal = ref(false)
const deviationReason = ref('')

const isQcFormDirty = computed(() => {
  if (showSamplingModal.value) {
    return Boolean(samplingForm.value.note || samplingForm.value.moistureEst)
  }
  if (showChecklistModal.value) {
    return checklistStates.value.some(s => s.status !== null)
  }
  if (showDeviationModal.value) {
    return (deviationReason.value || '').trim().length > 0
  }
  return false
})

const hasUnsavedTransaction = computed(() => isQcFormDirty.value || showVerificationModal.value || showGspPaModal.value ||
  (showSamplingModal.value && (samplingForm.value.visual !== 'Normal' || samplingForm.value.odor !== 'Normal')) ||
  (showChecklistModal.value && checklistStates.value.some(s => s.photo)))
useUnsavedWarning(hasUnsavedTransaction)
useTransactionDeepLink({
  fetchTrucks: truckStore.fetchTrucks,
  trucks: qcTrucks,
  detailsTrucks: computed(() => truckStore.trucks.filter(t =>
    (t.status === 'REGISTERED' && getProcessType(t) === 'GBJ') ||
    t.status === 'WEIGH_IN_DONE' ||
    (t.status === 'WAREHOUSE_DONE' && ['GBB', 'GSP'].includes(getProcessType(t))))),
  selectDetails: (truck) => { selectedTruck.value = truck; showDetailsModal.value = true },
  selectedTruck,
  selectTruck: (truck) => {
    showSamplingModal.value = false
    showChecklistModal.value = false
    showDeviationModal.value = false
    showVerificationModal.value = false
    showGspPaModal.value = false
    selectTruck(truck)
  },
  revealTruck: (truck) => {
    searchQuery.value = ''
    selectedWarehouse.value = 'ALL'
    currentPage.value = Math.floor(qcTrucks.value.findIndex(t => t.id === truck.id) / 10) + 1
  },
})

const handlePhotoUpload = (event, index) => {
  const file = event.target.files[0]
  if (!file) return

  const reader = new FileReader()
  reader.onload = (e) => {
    const img = new Image()
    img.onload = () => {
      const canvas = document.createElement('canvas')
      let width = img.width
      let height = img.height
      
      const MAX_SIZE = 800
      if (width > height && width > MAX_SIZE) {
        height *= MAX_SIZE / width
        width = MAX_SIZE
      } else if (height > MAX_SIZE) {
        width *= MAX_SIZE / height
        height = MAX_SIZE
      }
      
      canvas.width = width
      canvas.height = height
      const ctx = canvas.getContext('2d')
      ctx.drawImage(img, 0, 0, width, height)
      
      const dataUrl = canvas.toDataURL('image/jpeg', 0.6)
      checklistStates.value[index].photo = dataUrl
    }
    img.src = e.target.result
  }
  reader.readAsDataURL(file)
}

const gbjEvaluation = computed(() => {
  return evaluateGbjChecklist(checklistStates.value, vehicleChecklist)
})

const isChecklistComplete = computed(() => gbjEvaluation.value.isComplete)
const checklistDoneCount = computed(() => gbjEvaluation.value.doneCount)
const checklistRemaining = computed(() => gbjEvaluation.value.remainingCount)
const hasNotOkItem = computed(() => gbjEvaluation.value.hasNotOk)

const submitGbjChecklist = async (decisionMode = 'NORMAL_PASS') => {
  if (isProcessing.value || !selectedTruck.value) return

  const evalRes = evaluateGbjChecklist(checklistStates.value, vehicleChecklist)
  if (!evalRes.isComplete) {
    toast.error('Please complete all 5 checklist items first!')
    return
  }

  if (decisionMode === 'APPROVED_WITH_DEVIATION') {
    deviationReason.value = ''
    showDeviationModal.value = true
    return
  }

  const isPass = decisionMode === 'NORMAL_PASS'
  const actionText = isPass ? 'Approve QC Vehicle' : 'Reject QC Vehicle'
  const ok = await confirm({
    title: `${actionText}?`,
    message: isPass
      ? `Confirm QC Vehicle Checklist PASS for fleet ${getPlateNumber(selectedTruck.value)}? The truck will proceed to GBJ Loading.`
      : `Confirm REJECT for fleet ${getPlateNumber(selectedTruck.value)} due to ${evalRes.notOkItems.length} NOT OK findings?`,
    type: isPass ? 'success' : 'danger',
    confirmText: isPass ? 'Yes, Pass Verification' : 'Yes, Reject Truck'
  })

  if (ok) {
    await executeGbjSubmit(decisionMode, null)
  }
}

const confirmDeviation = async () => {
  if (deviationReason.value.trim().length < 10) {
    toast.error('Deviation reason must be at least 10 characters.')
    return
  }
  await executeGbjSubmit('APPROVED_WITH_DEVIATION', deviationReason.value)
}

const executeGbjSubmit = async (decisionMode, reason) => {
  if (isProcessing.value || !selectedTruck.value) return
  isProcessing.value = true
  try {
    const payload = buildGbjQcPayload(checklistStates.value, vehicleChecklist, {
      decisionMode,
      deviationReason: reason,
    })

    const response = await qcStore.submitVehicleResult(selectedTruck.value.id, payload)
    const updatedTruck = response?.data || response
    if (updatedTruck) truckStore.upsertTruck(updatedTruck)

    if (decisionMode === 'NORMAL_PASS') {
      toast.success(`QC Vehicle Checklist ${getPlateNumber(selectedTruck.value)} APPROVED (PASS). Truck is ready for GBJ Loading.`)
    } else if (decisionMode === 'APPROVED_WITH_DEVIATION') {
      toast.success(`QC Vehicle Checklist ${getPlateNumber(selectedTruck.value)} APPROVED WITH DEVIATION. Truck is ready for GBJ Loading.`)
    } else {
      toast.error(`QC Vehicle Checklist ${getPlateNumber(selectedTruck.value)} REJECTED.`)
    }

    selectedTruck.value = null
    showChecklistModal.value = false
    showDeviationModal.value = false
  } catch (e) {
    showQcErrorToast('Failed to save GBJ QC Vehicle Checklist result', e)
  } finally {
    isProcessing.value = false
  }
}

const formatTime = formatPlantTime
const startQC = (truck) => { 
  // Normally we would just set state, but since it's already pending, we don't need to change status to processing.
  // We can just open the modal directly.
  showChecklistModal.value = true
}

const triggerStartQc = async (truck) => {
  if (truck.status === 'INCOMING_CHECK_PENDING' || truck.status === 'QC_VEHICLE_PENDING') {
    isProcessing.value = true;
    try {
      const response = await qcStore.startQcVehicle(truck.id, { inspector: authStore.user?.name || 'QC Admin' });
      const updatedTruck = response?.data || response;
      if (updatedTruck) {
        truckStore.upsertTruck(updatedTruck);
        selectedTruck.value = updatedTruck;
      }
    } catch(e) {
      showQcErrorToast('Failed to start QC', e);
      isProcessing.value = false;
      return false;
    }
    isProcessing.value = false;
  }
  return true;
}

// GSP PA State and Handlers
const showGspPaModal = ref(false);
const gspTestRound = ref(1);

const determineGspRound = (truck) => {
  if (!truck) return 1;
  if (truck.status === 'QC_RETEST_REQUIRED' || truck.gspTestRound === 2) return 2;
  const analyses = truck.qcProductAnalyses || [];
  const activeAnalyses = Array.isArray(analyses) ? analyses.filter(a => !a.isVoided) : [];
  if (activeAnalyses.some(a => Number(a.testRound) >= 1)) {
    if (truck.status === 'QC_VEHICLE_IN_PROGRESS') return 2;
  }
  const history = truck.statusHistory || [];
  if (Array.isArray(history) && history.some(h => h.newStatus === 'QC_RETEST_REQUIRED' || h.oldStatus === 'QC_RETEST_REQUIRED')) {
    if (truck.status === 'QC_VEHICLE_IN_PROGRESS') return 2;
  }
  return 1;
};

const openGspPaModal = async (truck, round) => {
  if (!truck) return;

  // Profile check for PA_EXEMPT (Section 22)
  if (truck.gspAnalysisProfile === 'PA_EXEMPT') {
    toast.error('Product has PA_EXEMPT status and does not require laboratory analysis.')
    return
  }

  const cargoName = (truck.product?.name || truck.cargoSubType || truck.cargoType || '').toUpperCase()
  if (cargoName.includes('SOLAR')) {
    toast.error('Solar commodity has PA_NOT_REQUIRED status and does not require laboratory analysis.')
    return
  }

  const determinedRound = round !== undefined && round !== null
    ? round
    : determineGspRound(truck);
  gspTestRound.value = determinedRound;

  // Canonical PA start for GSP:
  // Triggered when status is QC_VEHICLE_PENDING (Round 1) or QC_RETEST_REQUIRED (Round 2)
  if (truck.status === 'QC_VEHICLE_PENDING' || truck.status === 'QC_RETEST_REQUIRED') {
    isProcessing.value = true;
    try {
      const response = await qcStore.startProductAnalysis(truck.id);
      const updated = response?.data || response;
      const originalId = truck.id || truck.transactionId;
      const authoritativeId = updated?.id || updated?.transactionId || originalId;
      const effectiveRound = updated?.gspTestRound || determinedRound;
      gspTestRound.value = effectiveRound;
      const normalizedUpdated = {
        ...truck,
        ...updated,
        id: authoritativeId,
        gspTestRound: effectiveRound,
      };
      truckStore.upsertTruck(normalizedUpdated);
      selectedTruck.value = truckStore.getTruckById(authoritativeId) || normalizedUpdated;
    } catch (e) {
      showQcErrorToast('Failed to start PA analysis', e);
      isProcessing.value = false;
      return;
    } finally {
      isProcessing.value = false;
    }
  } else {
    selectedTruck.value = truck;
  }

  showGspPaModal.value = true;
};

const handleGspPaSubmit = async (payload) => {
  if (!selectedTruck.value || isProcessing.value) return;
  isProcessing.value = true;
  try {
    const res = await api.post(`/qc/product-analysis/${selectedTruck.value.id}`, {
      ...payload,
      revision: selectedTruck.value.revision,
    });
    const data = res.data;
    toast.success(data.message || 'PA analysis recorded successfully');
    await truckStore.fetchTrucks();
    await qcStore.fetchQueue();
    selectedTruck.value = null;
    showGspPaModal.value = false;
  } catch (err) {
    showQcErrorToast('Failed to save PA analysis', err);
  } finally {
    isProcessing.value = false;
  }
};

const openQcStage1Modal = async (truck) => {
  if (!truck) return;
  const pType = getProcessType(truck);
  if (pType === 'GSP') {
    const round = determineGspRound(truck);
    await openGspPaModal(truck, round);
    return;
  }
  const mode = getQcStage1Mode(truck);
  if (mode === 'GBJ_VEHICLE_CHECK') {
    openGbjModal(truck);
  } else if (mode === 'SAMPLING_AWAL') {
    await openSamplingAwalModal(truck);
  } else {
    toast.error('Invalid transaction Process Type. QC cannot proceed.');
  }
};

const openSamplingAwalModal = async (truck) => {
  const mode = getQcStage1Mode(truck);
  if (mode !== 'SAMPLING_AWAL') {
    toast.error('Invalid transaction Process Type for Initial Sampling.');
    return;
  }
  const success = await triggerStartQc(truck);
  if (success) {
    samplingForm.value = { visual: 'Normal', odor: 'Normal', moistureEst: null, note: '' };
    showSamplingModal.value = true;
  }
}

const submitSamplingAwal = async (truck, passed) => {
  if (isProcessing.value) return;

  if (passed && !isSamplingValid.value) {
    toast.error('Validation failed. All three required (*) parameters must be filled: Visual Physical Sample, Sample Odor, and Estimated Moisture!');
    return;
  }

  if (!passed && (!samplingForm.value.note || !samplingForm.value.note.trim())) {
    toast.error('Rejection reason must be stated in the sampling notes field!');
    return;
  }

  const actionText = passed ? 'Approve Initial Sampling' : 'Reject Initial Sampling';
  const ok = await confirm({
    title: `${actionText}?`,
    message: `Confirm ${actionText.toLowerCase()} for fleet ${getPlateNumber(truck)}?`,
    type: passed ? 'success' : 'danger',
    confirmText: passed ? 'Yes, Approve' : 'Yes, Reject'
  });

  if (ok) {
    isProcessing.value = true;
    try {
      const payload = {
        result: passed ? 'PASS' : 'REJECT',
        vehicleCleanliness: true,
        vehicleOdor: samplingForm.value.odor === 'Normal',
        pestEvidence: true,
        vehicleCondition: samplingForm.value.visual === 'Normal',
        documentCompleteness: true,
        sealCondition: true,
        checklistItems: {
          initialMoisture: Number(samplingForm.value.moistureEst),
          items: [
            { label: 'Sampling Visual', ok: samplingForm.value.visual === 'Normal' },
            { label: 'Sampling Bau', ok: samplingForm.value.odor === 'Normal' },
            { label: 'Estimasi Moisture', ok: true, value: Number(samplingForm.value.moistureEst) }
          ]
        },
        notes: samplingForm.value.note || (passed ? 'Passed QC initial sampling' : 'Rejected at QC initial sampling')
      };

      const response = await qcStore.submitVehicleResult(truck.id, payload);
      const updatedTruck = response?.data || response;
      if (updatedTruck) truckStore.upsertTruck(updatedTruck);

      const targetWarehouse = getProcessType(truck) === 'GSP' ? 'GSP Warehouse' : 'GBB Warehouse';
      if (passed) {
        toast.success(`Initial Sampling ${getPlateNumber(truck)} approved. Ready for unloading at ${targetWarehouse}.`);
      } else {
        toast.error(`Initial Sampling ${getPlateNumber(truck)} REJECTED.`);
      }

      selectedTruck.value = null;
      showSamplingModal.value = false;
    } catch (e) {
      showQcErrorToast('Failed to save initial sampling result', e);
    } finally {
      isProcessing.value = false;
    }
  }
};

const openGbbModal = async (truck) => {
  const success = await triggerStartQc(truck);
  if (success) showVerificationModal.value = true;
}

const openGbjModal = async (truck) => {
  const mode = getQcStage1Mode(truck);
  if (mode !== 'GBJ_VEHICLE_CHECK') {
    toast.error('Transaction is not a GBJ process.');
    return;
  }
  checklistStates.value = vehicleChecklist.map(() => ({ status: null, photo: null }));
  const success = await triggerStartQc(truck);
  if (success) showChecklistModal.value = true;
}

const verifyIncomingDecision = async (truck, decisionType) => {
  if (isProcessing.value) return;

  if (decisionType === 'APPROVE_CLEAN' || decisionType === 'APPROVE_NOTE') {
    if (!qcForm.value.bau || !qcForm.value.warna || qcForm.value.kadarAir === null || qcForm.value.kadarAir === '' || qcForm.value.totalFM === null || qcForm.value.totalFM === '') {
      toast.error('Validation failed. Please complete all required (*) lab analysis parameters!');
      return;
    }
  }

  const invalidPercents = getInvalidPercentLabels([
    { label: 'Moisture Content', value: qcForm.value.kadarAir },
    { label: 'Total FM', value: qcForm.value.totalFM },
    { label: 'Good Beans', value: qcForm.value.bijiOK },
  ]);
  if (invalidPercents.length > 0) {
    toast.error(`Validation failed: ${invalidPercents.join(', ')} value must be between 0% and 100%.`, 6000);
    return;
  }

  if ((decisionType === 'APPROVE_NOTE' || decisionType === 'REJECT') && (!qcForm.value.note || !qcForm.value.note.trim())) {
    toast.error(decisionType === 'APPROVE_NOTE' ? 'Notes / Concession Reason is required for Approve with Note!' : 'Rejection reason must be stated in the notes field!');
    return;
  }

  const isPass = decisionType !== 'REJECT';
  const actionLabel = decisionType === 'APPROVE_NOTE' ? 'Approve with Note (Accepted With Note)' : (isPass ? 'Approve' : 'Reject');
  const typeStyle = isPass ? 'success' : 'danger';
  const confirmBtnText = decisionType === 'APPROVE_NOTE' ? 'Yes, Accept With Note' : (isPass ? 'Approve' : 'Yes, Reject');

  const ok = await confirm({ title: `Confirm ${actionLabel}?`, message: `Proceed with ${actionLabel} for truck plate ${getPlateNumber(truck)}?`, type: typeStyle, confirmText: confirmBtnText });
  if (ok) {
    isProcessing.value = true;
    try {
      const finalNote = decisionType === 'APPROVE_NOTE' 
        ? `[ACCEPTED WITH NOTE] ${qcForm.value.note.trim()}` 
        : (qcForm.value.note || (isPass ? 'Passed GBB quality lab analysis' : 'Rejected by quality lab result'));

      const payload = {
        result: isPass ? 'PASS' : 'REJECT',
        odor: qcForm.value.bau,
        color: qcForm.value.warna,
        moisture: Number(qcForm.value.kadarAir),
        foreignMatter: Number(qcForm.value.totalFM),
        goodBeanPercentage: Number(qcForm.value.bijiOK || 0),
        sampleWeight: qcForm.value.sampleWeight ? Number(qcForm.value.sampleWeight) : null,
        beanCondition: Number(qcForm.value.bijiOK || 100) >= 80,
        notes: finalNote
      };

      const response = await qcStore.submitIncomingResult(truck.id, payload);
      const updatedTruck = response?.data || response;
      if (updatedTruck) truckStore.upsertTruck(updatedTruck);

      if (isPass) {
        toast.success(`Quality Analysis ${getPlateNumber(truck)} approved (${decisionType === 'APPROVE_NOTE' ? 'With Note' : 'Clean'}). Proceed to Weighbridge Out.`);
      } else {
        toast.error(`Quality Analysis ${getPlateNumber(truck)} REJECTED.`);
      }

      selectedTruck.value = null;
      showVerificationModal.value = false;
    } catch (e) {
      showQcErrorToast('Failed to save quality analysis', e);
    } finally {
      isProcessing.value = false;
    }
  }
};
</script>

