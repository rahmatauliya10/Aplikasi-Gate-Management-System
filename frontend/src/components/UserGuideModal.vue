<template>
  <teleport to="body">
  <transition name="modal">
    <div v-if="isOpen" class="fixed inset-0 z-[9999] flex items-center justify-center p-3 sm:p-6"
      style="background:rgba(2,8,23,0.7);backdrop-filter:blur(10px);-webkit-backdrop-filter:blur(10px);"
      @click.self="close">
      <div class="modal-panel rounded-2xl overflow-hidden flex flex-col max-h-[95vh] sm:max-h-[92vh] transition-all duration-500 w-[97vw] sm:w-[90vw] lg:w-[80vw] max-w-4xl mx-auto"
        style="background: white; box-shadow: 0 25px 80px rgba(0,0,0,0.4), 0 0 0 1px rgba(74,139,223,0.1);">

        <!-- Header -->
        <div class="px-4 sm:px-6 py-4 sm:py-5 flex justify-between items-center shrink-0"
          style="background: linear-gradient(135deg, #FFFFFF, #E6F0FA); border-bottom: 1px solid rgba(74,139,223,0.15);">
          <div class="flex items-center space-x-3">
            <div class="w-10 h-10 sm:w-12 sm:h-12 rounded-xl flex items-center justify-center"
              style="background: linear-gradient(135deg, rgba(74,139,223,0.2), rgba(160,0,109,0.1)); border: 1px solid rgba(74,139,223,0.3);">
              <span class="material-icons text-[#4A8BDF] text-xl sm:text-2xl">menu_book</span>
            </div>
            <div>
              <h2 class="text-lg sm:text-xl font-black text-[#4A8BDF] tracking-tight">User Guide</h2>
              <p class="text-[10px] sm:text-xs font-bold text-slate-500 uppercase tracking-widest mt-0.5">Detailed Operational Guide for Gate Management System</p>
            </div>
          </div>
          <button @click="close"
            class="w-8 h-8 rounded-lg flex items-center justify-center transition-all duration-300 hover:bg-red-50 hover:text-red-500 text-slate-400">
            <span class="material-icons text-lg">close</span>
          </button>
        </div>

        <!-- Body -->
        <div class="p-4 sm:p-6 overflow-y-auto flex-1 custom-scrollbar space-y-6" style="background: #F8FAFC;">
          <!-- Intro -->
          <div class="bg-blue-50/50 border border-blue-100 rounded-xl p-4">
            <p class="text-xs sm:text-sm text-slate-700 font-medium leading-relaxed">
              This comprehensive guide outlines all operational steps across the weighbridge, QC, warehouse, and security gatehouse in **GMS V6**. The system prevents material reconciliation fraud via automated weight deviation checks and enforces strict user account lifecycle security.
            </p>
          </div>

          <!-- Section 1: Main Business Flows (GBB, GBJ, GSP) -->
          <div class="space-y-3">
            <h3 class="text-xs sm:text-sm font-black text-slate-800 uppercase tracking-widest flex items-center gap-2">
              <span class="material-icons text-[#4A8BDF] text-lg">alt_route</span> Business Flows &amp; Warehouse Types
            </h3>
            <div class="grid grid-cols-1 md:grid-cols-3 gap-4">
              <!-- GBB -->
              <div class="bg-white p-4 rounded-xl border border-slate-200 shadow-sm space-y-2">
                <div class="flex items-center gap-2 border-b pb-1.5">
                  <span class="w-2.5 h-2.5 rounded-full bg-[#4A8BDF]"></span>
                  <h4 class="text-xs font-black text-slate-800 uppercase tracking-wider">GBB (Incoming Raw Materials)</h4>
                </div>
                <p class="text-[10px] text-slate-500 font-medium leading-relaxed">
                  Used for receiving wet or dry raw materials from suppliers.
                </p>
                <ol class="text-[10px] text-slate-600 font-bold list-decimal pl-4 space-y-1">
                  <li>Security: Check-In Registration</li>
                  <li>Weighbridge: Weigh-In (Gross)</li>
                  <li>QC: Sampling &amp; Lab Quality Inspection</li>
                  <li>Warehouse: Unloading &amp; Confirmation</li>
                  <li>Weighbridge: Weigh-Out (Tare)</li>
                  <li>Security: Gate-Out Confirmation</li>
                </ol>
              </div>

              <!-- GBJ -->
              <div class="bg-white p-4 rounded-xl border border-slate-200 shadow-sm space-y-2">
                <div class="flex items-center gap-2 border-b pb-1.5">
                  <span class="w-2.5 h-2.5 rounded-full bg-[#A0006D]"></span>
                  <h4 class="text-xs font-black text-slate-800 uppercase tracking-wider">GBJ (Outbound Finished Goods)</h4>
                </div>
                <p class="text-[10px] text-slate-500 font-medium leading-relaxed">
                  Used for dispatching finished goods out of the plant using carrier fleets.
                </p>
                <ol class="text-[10px] text-slate-600 font-bold list-decimal pl-4 space-y-1">
                  <li>Security: Check-In Registration</li>
                  <li>Weighbridge: Weigh-In (Tare / Empty)</li>
                  <li>QC: Truck Physical Readiness Check</li>
                  <li>Warehouse: Goods Loading</li>
                  <li>Weighbridge: Weigh-Out (Gross / Loaded)</li>
                  <li>Security: Gate-Out Confirmation</li>
                </ol>
              </div>

              <!-- GSP -->
              <div class="bg-white p-4 rounded-xl border border-slate-200 shadow-sm space-y-2">
                <div class="flex items-center gap-2 border-b pb-1.5">
                  <span class="w-2.5 h-2.5 rounded-full bg-emerald-500"></span>
                  <h4 class="text-xs font-black text-slate-800 uppercase tracking-wider">GSP (Spare Parts &amp; Auxiliaries)</h4>
                </div>
                <p class="text-[10px] text-slate-500 font-medium leading-relaxed">
                  Used for receiving utility, fuel, chemical, spare-part, and supporting logistics materials.
                </p>
                <ol class="text-[10px] text-slate-600 font-bold list-decimal pl-4 space-y-1">
                  <li>Security: Check-In Registration</li>
                  <li>Weighbridge: Weigh-In</li>
                  <li>QC: Product Analysis (PA) if required</li>
                  <li>Warehouse: Pre-Unloading Check &amp; Receiving</li>
                  <li>Weighbridge: Weigh-Out</li>
                  <li>Security: Gate-Out Confirmation</li>
                </ol>
              </div>
            </div>
          </div>

          <!-- Section 2: Role-Based Guide -->
          <div class="space-y-3">
            <h3 class="text-xs sm:text-sm font-black text-slate-800 uppercase tracking-widest flex items-center gap-2">
              <span class="material-icons text-[#A0006D] text-lg">groups</span> Role Tasks &amp; Responsibilities
            </h3>
            <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
              <!-- Security -->
              <div class="bg-white border border-slate-200 rounded-xl overflow-hidden shadow-sm">
                <div class="bg-slate-50 px-4 py-2.5 border-b border-slate-100 flex items-center gap-2">
                  <span class="material-icons text-[#4A8BDF]">security</span>
                  <h4 class="text-xs sm:text-sm font-black text-slate-800">1. Security (Gatehouse Officer)</h4>
                </div>
                <div class="p-4 space-y-2.5 text-[11px] text-slate-600 font-medium">
                  <p class="font-bold text-slate-800">Vehicle Check-In Procedure:</p>
                  <ul class="list-disc pl-4 space-y-1">
                    <li>Verify driver documents (License, Delivery Note, PO).</li>
                    <li>Enter the license plate accurately (example: **B1234XYZ** without spaces).</li>
                    <li>Select the destination warehouse process type (**GBB**, **GBJ**, or **GSP**).</li>
                    <li>If the plate triggers a *Duplicate Active* flag, deny check-in until the previous queue finishes.</li>
                  </ul>
                  <p class="font-bold text-slate-800 mt-2 border-t pt-2">Vehicle Check-Out Procedure:</p>
                  <ul class="list-disc pl-4 space-y-1">
                    <li>Only allow Check-Out when the transaction status is **WEIGH_OUT_DONE**.</li>
                    <li>Verify truck door seals (if applied) before releasing the exit gate.</li>
                  </ul>
                </div>
              </div>

              <!-- Weighbridge Operator -->
              <div class="bg-white border border-slate-200 rounded-xl overflow-hidden shadow-sm">
                <div class="bg-slate-50 px-4 py-2.5 border-b border-slate-100 flex items-center gap-2">
                  <span class="material-icons text-[#3A6ABF]">scale</span>
                  <h4 class="text-xs sm:text-sm font-black text-slate-800">2. Weighbridge Operator</h4>
                </div>
                <div class="p-4 space-y-2.5 text-[11px] text-slate-600 font-medium">
                  <p class="font-bold text-slate-800">Weigh-In &amp; Weigh-Out Procedure:</p>
                  <ul class="list-disc pl-4 space-y-1">
                    <li>Ensure all vehicle tires are fully on the weighbridge platform (sensors unobstructed).</li>
                    <li>Enter vehicle weight according to the digital scale indicator reading.</li>
                    <li>The system enforces tare weight strictly lighter than gross weight: `Tare Weight < Gross Weight`.</li>
                    <li>**Auto Fraud Detection:** The system computes `Deviation = |Net Weight - Actual Weight|`. Deviation **&gt; 2%** triggers a Warning, while **&gt; 5%** triggers a Critical Alert logged in the audit trail.</li>
                  </ul>
                </div>
              </div>

              <!-- QC Inspector -->
              <div class="bg-white border border-slate-200 rounded-xl overflow-hidden shadow-sm">
                <div class="bg-slate-50 px-4 py-2.5 border-b border-slate-100 flex items-center gap-2">
                  <span class="material-icons text-emerald-500">biotech</span>
                  <h4 class="text-xs sm:text-sm font-black text-slate-800">3. Quality Control (QC Inspector)</h4>
                </div>
                <div class="p-4 space-y-2.5 text-[11px] text-slate-600 font-medium">
                  <p class="font-bold text-slate-800">Quality &amp; Readiness Inspection Procedure:</p>
                  <ul class="list-disc pl-4 space-y-1">
                    <li>Perform cargo physical sampling (raw materials) or truck box cleanliness checks (finished goods).</li>
                    <li>Input lab test parameters (moisture, foreign matter, PA values) objectively.</li>
                    <li>Record inspection decision: **Passed** or **Rejected**.</li>
                    <li>If rejected, clearly document the rejection reason and attach supporting photo proof where required.</li>
                  </ul>
                </div>
              </div>

              <!-- Warehouse Operator -->
              <div class="bg-white border border-slate-200 rounded-xl overflow-hidden shadow-sm">
                <div class="bg-slate-50 px-4 py-2.5 border-b border-slate-100 flex items-center gap-2">
                  <span class="material-icons text-amber-500">warehouse</span>
                  <h4 class="text-xs sm:text-sm font-black text-slate-800">4. Warehouse Operator</h4>
                </div>
                <div class="p-4 space-y-2.5 text-[11px] text-slate-600 font-medium">
                  <p class="font-bold text-slate-800">Loading &amp; Unloading Procedure:</p>
                  <ul class="list-disc pl-4 space-y-1">
                    <li>Click **Start Loading / Unloading** when physical dock activity begins.</li>
                    <li>Verify the carrier's physical delivery note (SJ) documents.</li>
                    <li>Input the actual bag count or quantity received or loaded onto the truck.</li>
                    <li>Attach photo evidence of cargo condition if required, then click **Complete Warehouse**.</li>
                  </ul>
                </div>
              </div>
            </div>
          </div>

          <!-- Section 3: Password & Account Session Security -->
          <div class="space-y-3">
            <h3 class="text-xs sm:text-sm font-black text-slate-800 uppercase tracking-widest flex items-center gap-2">
              <span class="material-icons text-rose-500 text-lg">admin_panel_settings</span> Account Security Policy &amp; Password Lifecycle
            </h3>
            <div class="bg-white border border-slate-200 rounded-xl shadow-sm p-4 text-[11px] font-medium space-y-2.5 leading-relaxed text-slate-600">
              <div class="flex items-start gap-2">
                <span class="material-icons text-rose-500 text-sm mt-0.5">security_update_warning</span>
                <div>
                  <b>Forced Password Change:</b> 
                  New accounts or accounts reset by an administrator are flagged with `mustChangePassword=true`. Operational routes are blocked until you update your password on first login.
                </div>
              </div>
              <div class="flex items-start gap-2">
                <span class="material-icons text-amber-500 text-sm mt-0.5">key</span>
                <div>
                  <b>Password Complexity Policy:</b> 
                  Your new password must differ from the current password, contain 8–72 characters, and include lowercase (a-z), uppercase (A-Z), and numeric (0-9) characters.
                </div>
              </div>
              <div class="flex items-start gap-2">
                <span class="material-icons text-[#3A6ABF] text-sm mt-0.5">hourglass_empty</span>
                <div>
                  <b>Temporary Password Validity:</b> 
                  Temporary passwords issued by an administrator expire by default after **24 hours**. Use and replace the temporary password before expiry.
                </div>
              </div>
            </div>
          </div>

          <!-- Section 4: Troubleshooting Tips & Admin Contact -->
          <div class="grid grid-cols-1 lg:grid-cols-2 gap-4">
            <!-- Tips -->
            <div class="space-y-3">
              <h3 class="text-xs sm:text-sm font-black text-slate-800 uppercase tracking-widest flex items-center gap-2">
                <span class="material-icons text-amber-500 text-lg">lightbulb</span> Daily Operational Tips
              </h3>
              <ul class="list-disc pl-5 text-[11px] text-slate-600 font-medium space-y-2 bg-white border border-slate-200 rounded-xl shadow-sm p-4 h-[180px] overflow-y-auto">
                <li>Verify local weighbridge network connectivity before starting your shift.</li>
                <li>Do not refresh the page while weighbridge or warehouse data submission is loading.</li>
                <li>Use the latest Google Chrome browser for optimal queue board and modal rendering.</li>
                <li>Compress any screenshot or document exceeding the 10 MB system upload limit.</li>
                <li>If menu routes disappear, check whether your account role changed and log in again.</li>
              </ul>
            </div>

            <!-- Troubleshooting -->
            <div class="space-y-3">
              <h3 class="text-xs sm:text-sm font-black text-slate-800 uppercase tracking-widest flex items-center gap-2">
                <span class="material-icons text-red-500 text-lg">build</span> Quick Troubleshooting Guide
              </h3>
              <div class="overflow-x-auto border border-slate-200 rounded-xl shadow-sm bg-white h-[180px] custom-scrollbar overflow-y-auto">
                <table class="w-full text-[11px] text-left">
                  <thead class="bg-slate-50 font-black text-slate-600 uppercase sticky top-0">
                    <tr>
                      <th class="px-3 py-2 border-b">Issue</th>
                      <th class="px-3 py-2 border-b">Possible Cause</th>
                      <th class="px-3 py-2 border-b">Solution</th>
                    </tr>
                  </thead>
                  <tbody class="text-slate-600 font-medium divide-y divide-slate-100">
                    <tr>
                      <td class="px-3 py-2">Account locked</td>
                      <td class="px-3 py-2">Wrong password &gt; 5x</td>
                      <td class="px-3 py-2">Contact Admin for reset</td>
                    </tr>
                    <tr>
                      <td class="px-3 py-2">Error 403 Forbidden</td>
                      <td class="px-3 py-2">Insufficient role access</td>
                      <td class="px-3 py-2">Ask admin to verify role permissions</td>
                    </tr>
                    <tr>
                      <td class="px-3 py-2">Scale reading unavailable</td>
                      <td class="px-3 py-2">Scale serial cable loose</td>
                      <td class="px-3 py-2">Secure COM/USB scale cable</td>
                    </tr>
                    <tr>
                      <td class="px-3 py-2">Upload failed</td>
                      <td class="px-3 py-2">File exceeds 10MB</td>
                      <td class="px-3 py-2">Compress image to lower resolution</td>
                    </tr>
                    <tr>
                      <td class="px-3 py-2">Unexpected session timeout</td>
                      <td class="px-3 py-2">Access token expired</td>
                      <td class="px-3 py-2">Sign in again when prompted</td>
                    </tr>
                  </tbody>
                </table>
              </div>
            </div>
          </div>
          
        </div>

        <!-- Footer -->
        <div class="px-4 sm:px-6 py-4 flex flex-col sm:flex-row justify-between items-center shrink-0 gap-3"
          style="background: #FAFBFF; border-top: 1px solid #E8EEF7;">
          <p class="text-[10px] sm:text-[11px] text-slate-500 font-medium italic text-center sm:text-left flex items-center">
            <span class="material-icons text-amber-500 text-[14px] mr-1.5">info</span>
            Need further technical assistance? Contact Lead Admin: 
            <a href="mailto:rahmat.auliya@kapalapi.co.id?subject=GMS%20Support%20Request" class="text-[#4A8BDF] font-bold hover:underline ml-1">rahmat.auliya@kapalapi.co.id</a>
          </p>
          <button @click="close" class="w-full sm:w-auto group relative overflow-hidden flex justify-center items-center space-x-1.5 px-6 py-2.5 rounded-xl transition-all duration-300 hover:shadow-md active:scale-[0.97]"
            style="background: linear-gradient(135deg, #4A8BDF, #3A6ABF); box-shadow: 0 4px 12px rgba(74,139,223,0.25);">
            <span class="text-xs font-black text-white uppercase tracking-widest">Got It</span>
          </button>
        </div>

      </div>
    </div>
  </transition>
  </teleport>
</template>

<script setup>
import { defineProps, defineEmits } from 'vue'

const props = defineProps({
  isOpen: { type: Boolean, required: true }
})
const emit = defineEmits(['close'])
const close = () => emit('close')
</script>

<style scoped>
.modal-enter-active { transition: opacity 0.3s ease-out; }
.modal-leave-active { transition: opacity 0.2s ease-in; }
.modal-enter-from, .modal-leave-to { opacity: 0; }

.modal-enter-active .modal-panel {
  animation: modalSpringUp 0.4s cubic-bezier(0.34, 1.56, 0.64, 1) forwards;
}
.modal-leave-active .modal-panel {
  animation: modalDown 0.2s ease-in forwards;
}
@keyframes modalSpringUp {
  0%   { opacity: 0; transform: translateY(30px) scale(0.95); }
  60%  { opacity: 1; transform: translateY(-2px) scale(1.01); }
  100% { opacity: 1; transform: translateY(0) scale(1); }
}
@keyframes modalDown {
  from { opacity: 1; transform: translateY(0) scale(1); }
  to   { opacity: 0; transform: translateY(10px) scale(0.97); }
}
</style>
