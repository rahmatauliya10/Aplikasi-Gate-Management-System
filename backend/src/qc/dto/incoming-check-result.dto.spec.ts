import { validate } from 'class-validator';
import { plainToInstance } from 'class-transformer';
import { IncomingCheckResultDto } from './incoming-check-result.dto';

describe('IncomingCheckResultDto Validation', () => {
  const validPayload = {
    result: 'PASS',
    odor: 'Normal',
    color: 'Normal',
    moisture: 11.65,
    foreignMatter: 0.56,
    goodBeanPercentage: 89.5,
  };

  it('validates successfully for 0-100 percentage values', async () => {
    const dto = plainToInstance(IncomingCheckResultDto, validPayload);
    const errors = await validate(dto);
    expect(errors).toHaveLength(0);
  });

  it('returns clear Indonesian messages when percentage fields exceed 100', async () => {
    const dto = plainToInstance(IncomingCheckResultDto, {
      ...validPayload,
      moisture: 123,
      foreignMatter: 123,
      goodBeanPercentage: 123,
    });
    const errors = await validate(dto);
    const messages = errors.flatMap((e) => Object.values(e.constraints || {}));

    expect(messages).toEqual(
      expect.arrayContaining([
        'Moisture Content maksimal 100%.',
        'Total FM maksimal 100%.',
        'Good Beans maksimal 100%.',
      ]),
    );
  });

  it('returns clear Indonesian messages when percentage fields are below 0', async () => {
    const dto = plainToInstance(IncomingCheckResultDto, {
      ...validPayload,
      moisture: -1,
      foreignMatter: -2,
      goodBeanPercentage: -3,
    });
    const errors = await validate(dto);
    const messages = errors.flatMap((e) => Object.values(e.constraints || {}));

    expect(messages).toEqual(
      expect.arrayContaining([
        'Moisture Content minimal 0%.',
        'Total FM minimal 0%.',
        'Good Beans minimal 0%.',
      ]),
    );
  });
});
