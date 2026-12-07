import { describe, it, expect, vi, beforeEach } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import { createPinia, setActivePinia } from 'pinia';
import { nextTick } from 'vue';
import { getErrorMessage } from '../utils/errorMessage';
import QCVerification from '../views/QCVerification.vue';
import { useTruckStore } from '../stores/truckStore';
import { useQcStore } from '../stores/qcStore';
import qcService from '../services/qcService';

vi.mock('../components/PageHeader.vue', () => ({
  default: { template: '<div class="page-header"><slot /></div>' },
}));
vi.mock('../components/StepTimeline.vue', () => ({
  default: { template: '<div class="step-timeline"></div>' },
}));
vi.mock('../components/StatusBadge.vue', () => ({
  default: { template: '<span class="status-badge"><slot /></span>' },
}));
vi.mock('../components/ProcessTimerBadge.vue', () => ({
  default: { template: '<div class="timer-badge"></div>' },
}));
vi.mock('../components/Pagination.vue', () => ({
  default: { template: '<div class="pagination"></div>' },
}));
vi.mock('../components/TruckDetailsModal.vue', () => ({
  default: { template: '<div class="truck-details-modal"></div>' },
}));
vi.mock('../components/qc/CoalAnalysisForm.vue', () => ({
  default: { template: '<div />', props: ['transaction', 'testRound', 'isSubmitting'] },
}));
vi.mock('../components/qc/ChemicalPacForm.vue', () => ({
  default: { template: '<div />', props: ['transaction', 'isSubmitting'] },
}));
vi.mock('../components/qc/ChemicalRapidKlenForm.vue', () => ({
  default: { template: '<div />', props: ['transaction', 'isSubmitting'] },
}));
vi.mock('../components/qc/UtilityDispositionModal.vue', () => ({
  default: { template: '<div />', props: ['show', 'isSubmitting'] },
}));

const mockToast = {
  success: vi.fn(),
  error: vi.fn(),
  warning: vi.fn(),
  info: vi.fn(),
};

vi.mock('../composables/useToast', () => ({
  useToast: () => mockToast,
}));

vi.mock('../composables/useConfirm', () => ({
  useConfirm: () => ({
    confirm: vi.fn().mockResolvedValue(true),
  }),
}));

vi.mock('vue-router', () => ({
  useRouter: () => ({ push: vi.fn() }),
  useRoute: () => ({ query: {} }),
}));

describe('errorMessage & QCVerification incoming quality analysis error details', () => {
  beforeEach(() => {
    setActivePinia(createPinia());
    vi.clearAllMocks();
  });

  it('getErrorMessage combines multiple validation details cleanly', () => {
    const err = {
      response: {
        status: 400,
        data: {
          message: 'Moisture Content maksimal 100%.',
          details: [
            'Moisture Content maksimal 100%.',
            'Total FM maksimal 100%.',
            'Good Beans maksimal 100%.',
          ],
        },
      },
    };
    expect(getErrorMessage(err)).toBe(
      'Moisture Content maksimal 100%.; Total FM maksimal 100%.; Good Beans maksimal 100%.',
    );
  });

  it('blocks >100% values in frontend with specific field names before calling API', async () => {
    const truckStore = useTruckStore();
    const qcStore = useQcStore();
    const gbbTruck = {
      id: 'tx-gbb-1',
      plateNumber: 'B 1234 CA',
      processType: 'GBB',
      status: 'INCOMING_CHECK_IN_PROGRESS',
    };
    vi.spyOn(truckStore, 'fetchTrucks').mockResolvedValue([gbbTruck]);
    vi.spyOn(qcService, 'getQueue').mockResolvedValue({ data: [gbbTruck] });
    const submitSpy = vi.spyOn(qcStore, 'submitIncomingResult');

    const wrapper = mount(QCVerification, { global: { stubs: { teleport: true } } });
    await flushPromises();

    wrapper.vm.selectedTruck = gbbTruck;
    wrapper.vm.qcForm = {
      bau: 'Normal',
      warna: 'Normal',
      kadarAir: 123,
      totalFM: 123,
      bijiOK: 123,
      status: 'ACCEPTED',
      note: '',
      pic: 'System Admin',
    };
    await nextTick();

    await wrapper.vm.verifyIncomingDecision(gbbTruck, 'APPROVE_CLEAN');

    expect(submitSpy).not.toHaveBeenCalled();
    expect(mockToast.error).toHaveBeenCalledWith(
      'Validation failed: Moisture Content (123%), Total FM (123%), Good Beans (123%) value must be between 0% and 100%.',
      6000,
    );
  });

  it('displays backend error reason when submitIncomingResult fails', async () => {
    const truckStore = useTruckStore();
    const qcStore = useQcStore();
    const gbbTruck = {
      id: 'tx-gbb-2',
      plateNumber: 'B 5678 CA',
      processType: 'GBB',
      status: 'INCOMING_CHECK_IN_PROGRESS',
    };
    vi.spyOn(truckStore, 'fetchTrucks').mockResolvedValue([gbbTruck]);
    vi.spyOn(qcService, 'getQueue').mockResolvedValue({ data: [gbbTruck] });
    vi.spyOn(qcStore, 'submitIncomingResult').mockRejectedValue({
      response: {
        status: 400,
        data: {
          message: 'Transaksi tidak berada pada status INCOMING_CHECK_IN_PROGRESS.',
        },
      },
    });

    const wrapper = mount(QCVerification, { global: { stubs: { teleport: true } } });
    await flushPromises();

    wrapper.vm.selectedTruck = gbbTruck;
    wrapper.vm.qcForm = {
      bau: 'Normal',
      warna: 'Normal',
      kadarAir: 11.5,
      totalFM: 0.5,
      bijiOK: 90,
      status: 'ACCEPTED',
      note: '',
      pic: 'System Admin',
    };
    await nextTick();

    await wrapper.vm.verifyIncomingDecision(gbbTruck, 'APPROVE_CLEAN');

    expect(mockToast.error).toHaveBeenCalledWith(
      'Failed to save quality analysis: Transaksi tidak berada pada status INCOMING_CHECK_IN_PROGRESS.',
      6000,
    );
  });
});
