export const WAREHOUSES = {
  GBB: "GBB",
  GBJ: "GBJ",
  GSP: "GSP",
};

export const WAREHOUSE_LABELS = {
  GBB: "Raw Material Warehouse",
  GBJ: "Finished Goods Warehouse",
  GSP: "Sparepart Warehouse",
};

export const WAREHOUSE_OPTIONS = [
  { code: "GBB", name: "Raw Material Warehouse" },
  { code: "GBJ", name: "Finished Goods Warehouse" },
  { code: "GSP", name: "Sparepart Warehouse" },
];

export const getFlowByWarehouse = (warehouseCode) => {
  if (warehouseCode === 'GBJ') {
    return [
      'Gate Check-In',
      'Weighbridge In',
      'QC Vehicle Check',
      'GBJ Process',
      'Weighbridge Out',
      'Gate Check-Out'
    ];
  } else if (warehouseCode === 'GBB') {
    return [
      'Gate Check-In',
      'Weighbridge In',
      'GBB Process',
      'Incoming Coffee Analysis',
      'Weighbridge Out',
      'Gate Check-Out'
    ];
  } else if (warehouseCode === 'GSP') {
    return [
      'Gate Check-In',
      'Weighbridge In',
      'GSP Process',
      'Incoming Material Check',
      'Weighbridge Out',
      'Gate Check-Out'
    ];
  }
  return [];
};
