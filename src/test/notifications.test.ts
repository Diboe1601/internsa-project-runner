import { beforeEach, describe, expect, it, vi } from 'vitest';

const { from, select, eq, order, limit, update, is } = vi.hoisted(() => ({
  from: vi.fn(), select: vi.fn(), eq: vi.fn(), order: vi.fn(), limit: vi.fn(), update: vi.fn(), is: vi.fn(),
}));
vi.mock('@/internsa/lib/supabase', () => ({ supabase: { from } }));

import { fetchNotifications, markNotificationRead } from '@/internsa/lib/repository';

describe('account notifications', () => {
  beforeEach(() => {
    vi.resetAllMocks();
    const chain = { select, eq, order, limit, update, is };
    from.mockReturnValue(chain);
    select.mockReturnValue(chain);
    eq.mockReturnValue(chain);
    order.mockReturnValue(chain);
    update.mockReturnValue(chain);
  });

  it('loads recent alerts only for the signed-in recipient', async () => {
    limit.mockResolvedValue({ data: [{ id: 'notice-1', recipient_id: 'student-1', event_type: 'guide_published', title: 'New guide posted', body: 'A guide is ready.', href: '/guides', related_id: 'guide-1', created_at: '2026-11-28T00:00:00Z', read_at: null }], error: null });

    const alerts = await fetchNotifications('student-1');

    expect(from).toHaveBeenCalledWith('notifications');
    expect(eq).toHaveBeenCalledWith('recipient_id', 'student-1');
    expect(order).toHaveBeenCalledWith('created_at', { ascending: false });
    expect(alerts[0]?.eventType).toBe('guide_published');
    expect(alerts[0]?.recipientId).toBe('student-1');
  });

  it('marks an alert read only for its intended account', async () => {
    is.mockResolvedValue({ error: null });

    await markNotificationRead('student-1', 'notice-1');

    expect(update).toHaveBeenCalledWith({ read_at: expect.any(String) });
    expect(eq).toHaveBeenNthCalledWith(1, 'id', 'notice-1');
    expect(eq).toHaveBeenNthCalledWith(2, 'recipient_id', 'student-1');
    expect(is).toHaveBeenCalledWith('read_at', null);
  });
});