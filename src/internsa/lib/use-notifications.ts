import { useEffect } from 'react';
import { useQuery, useQueryClient } from '@tanstack/react-query';
import { fetchNotifications, markNotificationRead } from './repository';
import { supabase } from './supabase';

export function useNotifications(userId?: string) {
  const queryClient = useQueryClient();
  const queryKey = ['account-notifications', userId] as const;
  const query = useQuery({
    queryKey,
    queryFn: () => userId ? fetchNotifications(userId) : Promise.resolve([]),
    enabled: Boolean(userId),
    refetchInterval: 15000,
    refetchOnWindowFocus: 'always',
    retry: false,
  });

  useEffect(() => {
    if (!userId || query.isError) return;
    const channel = supabase.channel(`notifications-${userId}`)
      .on('postgres_changes', {
        event: '*',
        schema: 'public',
        table: 'notifications',
        filter: `recipient_id=eq.${userId}`,
      }, () => {
        void queryClient.invalidateQueries({ queryKey });
      })
      .subscribe();

    return () => {
      void supabase.removeChannel(channel);
    };
  }, [userId, queryClient, query.isError]);

  const markRead = async (notificationId: string) => {
    if (!userId) return;
    await markNotificationRead(userId, notificationId);
    await queryClient.invalidateQueries({ queryKey });
  };

  return { ...query, markRead };
}