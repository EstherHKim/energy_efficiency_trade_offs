package org.agoncal.application.petstore.messaging;

import javax.annotation.Resource;
import javax.ejb.Stateless;
import javax.inject.Inject;
import javax.jms.DeliveryMode;
import javax.jms.JMSContext;
import javax.jms.JMSDestinationDefinition;
import javax.jms.Queue;

/**
 * VERSION B — EVENT architecture.
 *
 * Publishes an "order placed" event to a JMS queue. A message-driven bean
 * ({@link OrderFulfillmentMDB}) consumes the event and fulfils the order
 * immediately. This mirrors Edora's event-based design (MassTransit message bus);
 * the consumer stays idle until an event arrives, rather than polling the DB.
 *
 * The queue is declared here with {@link JMSDestinationDefinition} so no manual
 * server configuration is required (requires the WildFly "full" profile, which
 * includes the messaging-activemq subsystem).
 */
@JMSDestinationDefinition(
        name = "java:/jms/queue/OrderQueue",
        interfaceName = "javax.jms.Queue",
        destinationName = "OrderQueue")
@Stateless
public class OrderEventPublisher
{

   @Inject
   private JMSContext jmsContext;

   @Resource(lookup = "java:/jms/queue/OrderQueue")
   private Queue orderQueue;

   // Experimental knob: PERSISTENT (default) writes every message to the Artemis
   // journal (disk fsync) — durable but redundant here, since the order is already
   // durably persisted as a PENDING DB row. Set PETSTORE_JMS_PERSISTENT=false to use
   // NON_PERSISTENT and isolate pure messaging-dispatch cost from the duplicate
   // durable-write cost. Held constant within a run.
   private static final int DELIVERY_MODE =
            parseBool("PETSTORE_JMS_PERSISTENT", true) ? DeliveryMode.PERSISTENT : DeliveryMode.NON_PERSISTENT;

   public void publishOrderPlaced(Long orderId)
   {
      jmsContext.createProducer()
                .setDeliveryMode(DELIVERY_MODE)
                .send(orderQueue, String.valueOf(orderId));
   }

   private static boolean parseBool(String name, boolean def)
   {
      String v = System.getenv(name);
      if (v == null || v.isEmpty())
         return def;
      return !("false".equalsIgnoreCase(v.trim()) || "0".equals(v.trim()) || "no".equalsIgnoreCase(v.trim()));
   }
}
