import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { mount, flushPromises } from '@vue/test-utils';
import TruckDetailsModal from '../components/TruckDetailsModal.vue';

const mocks = vi.hoisted(() => ({
  auth: { user: { role: 'ADMIN' }, isAdmin: true },
  getById: vi.fn(),
}));

vi.mock('../stores/authStore', () => ({ useAuthStore: () => mocks.auth }));
vi.mock('../stores/truckStore', () => ({ useTruckStore: () => ({ correctOperationLogTruck: vi.fn() }) }));
vi.mock('../stores/settingsStore', () => ({ useSettingsStore: () => ({ weightTolerances: [] }) }));
vi.mock('../services/truckService', () => ({
  default: {
    getById: mocks.getById,
    getAuditHistory: vi.fn().mockResolvedValue({ data: { timeline: [], data: [] } }),
  },
}));
vi.mock('../services/qcService', () => ({
  default: {
    getProductAnalysisHistory: vi.fn().mockResolvedValue({ data: [] }),
    previewPaCorrection: vi.fn(),
  },
}));
vi.mock('../services/reopenPolicy', () => ({
  evaluatePaExemption: () => ({ exempt: false }),
  getAllowedReopenTargets: () => [],
  getReopenMatrix: vi.fn().mockResolvedValue({}),
}));
vi.mock('../utils/pdfGenerator', () => ({ printTruckReport: vi.fn() }));

let wrapper;

async function openModal(truck) {
  mocks.getById.mockResolvedValue({ data: truck });
  wrapper = mount(TruckDetailsModal, {
    props: { isOpen: true, truck },
    global: { stubs: { teleport: true, StatusBadge: true, ProcessTimerBadge: true, AuthenticatedImage: true } },
  });
  await flushPromises();
  return wrapper.vm.$.setupState;
}

describe('TruckDetailsModal — GBJ Warehouse Realization & Deviation', () => {
  beforeEach(() => vi.clearAllMocks());
  afterEach(() => wrapper?.unmount());

  it('displays actualWeight (kg) and calculates deviation when GBJProcess saves actualWeight with null actualQuantity', async () => {
    const gbjTruck = {
      id: 'tx-gbj-1',
      transactionNumber: 'GMS-20261125-0002',
      processType: 'GBJ',
      status: 'WEIGH_OUT_DONE',
      plateNumber: 'B 123 CA',
      tareWeight: 123,
      grossWeight: 4000,
      netWeight: 3877,
      actualWeight: 122311,
      actualQuantity: null,
      warehouseUnit: null,
      qcVehicleChecks: [],
      incomingMaterialChecks: [],
      attachments: [],
      weighbridgeRecords: [
        { id: 'wb-in', type: 'IN', weight: 123, isCurrent: true },
        { id: 'wb-out', type: 'OUT', weight: 4000, isCurrent: true },
      ],
      warehouseProcesses: [
        {
          id: 'wp-1',
          processType: 'GBJ',
          isCurrent: true,
          actualWeight: 122311,
          actualQuantity: null,
          unit: null,
        },
      ],
    };

    const vm = await openModal(gbjTruck);

    expect(vm.warehouseRealization).toBe(122311);
    expect(vm.formattedRealizationDisplay).toBe('122.311 kg');
    expect(vm.isUomMismatch).toBe(false);
    expect(vm.statusTonnage).toBe('CHECK / INVESTIGATE');
    expect(wrapper.text()).toContain('122.311 kg');
    expect(wrapper.text()).toContain('CHECK / INVESTIGATE');
  });

  it('displays non-KG unit and skips KG deviation calculation when GBJ only has non-KG actualQuantity', async () => {
    const gbjQtyTruck = {
      id: 'tx-gbj-2',
      transactionNumber: 'GMS-20261125-0003',
      processType: 'GBJ',
      status: 'WEIGH_OUT_DONE',
      plateNumber: 'B 999 CA',
      tareWeight: 5000,
      grossWeight: 15000,
      netWeight: 10000,
      actualWeight: null,
      actualQuantity: 12,
      warehouseUnit: 'BAG',
      qcVehicleChecks: [],
      incomingMaterialChecks: [],
      attachments: [],
      weighbridgeRecords: [
        { id: 'wb-in', type: 'IN', weight: 5000, isCurrent: true },
        { id: 'wb-out', type: 'OUT', weight: 15000, isCurrent: true },
      ],
      warehouseProcesses: [
        {
          id: 'wp-2',
          processType: 'GBJ',
          isCurrent: true,
          actualWeight: null,
          actualQuantity: 12,
          unit: 'BAG',
        },
      ],
    };

    const vm = await openModal(gbjQtyTruck);

    expect(vm.warehouseRealization).toBe(12);
    expect(vm.formattedRealizationDisplay).toBe('12 BAG');
    expect(vm.isUomMismatch).toBe(true);
    expect(wrapper.text()).toContain('12 BAG');
    expect(wrapper.text()).toContain('warehouse (BAG)');
  });
});
