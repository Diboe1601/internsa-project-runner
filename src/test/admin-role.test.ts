import { beforeEach, describe, expect, it, vi } from 'vitest';

const { from, select, eq, maybeSingle } = vi.hoisted(() => ({
  from: vi.fn(), select: vi.fn(), eq: vi.fn(), maybeSingle: vi.fn(),
}));
vi.mock('@/internsa/lib/supabase', () => ({ supabase: { from } }));

import { hasAdminRole } from '@/internsa/lib/repository';

describe('administrator access roles', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    const chain = { select, eq, maybeSingle };
    from.mockReturnValue(chain);
    select.mockReturnValue(chain);
    eq.mockReturnValue(chain);
  });

  it('grants administrator access only when the database role is admin', async () => {
    maybeSingle.mockResolvedValueOnce({ data: { role: 'admin' }, error: null });
    maybeSingle.mockResolvedValueOnce({ data: { role: 'student' }, error: null });
    maybeSingle.mockResolvedValueOnce({ data: null, error: null });

    await expect(hasAdminRole('admin-account-id')).resolves.toBe(true);
    await expect(hasAdminRole('student-account-id')).resolves.toBe(false);
    await expect(hasAdminRole('unassigned-account-id')).resolves.toBe(false);
    expect(from).toHaveBeenCalledWith('user_roles');
  });
});