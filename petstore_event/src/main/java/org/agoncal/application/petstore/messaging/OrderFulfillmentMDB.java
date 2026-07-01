package org.agoncal.application.petstore.messaging;

import org.agoncal.application.petstore.service.OrderFulfillmentService;

import javax.ejb.ActivationConfigProperty;
import javax.ejb.EJB;
import javax.ejb.MessageDriven;
import javax.jms.JMSException;
import javax.jms.Message;
import javax.jms.MessageListener;

/**
 * VERSION B — EVENT architecture.
 *
 * Message-driven bean that consumes "order placed" events from the JMS queue and
 * fulfils each order as soon as it arrives. It performs the SAME fulfilment work as
 * the polling version (via the shared {@link OrderFulfillmentService}); the only
 * difference between the two versions is how fulfilment is triggered — here by a
 * message, there by a timed DB poll.
 */
@MessageDriven(activationConfig = {
        @ActivationConfigProperty(propertyName = "destinationLookup", propertyValue = "java:/jms/queue/OrderQueue"),
        @ActivationConfigProperty(propertyName = "destinationType", propertyValue = "javax.jms.Queue")
})
public class OrderFulfillmentMDB implements MessageListener
{

   @EJB
   private OrderFulfillmentService fulfillmentService;

   @Override
   public void onMessage(Message message)
   {
      try
      {
         String body = message.getBody(String.class);
         fulfillmentService.fulfill(Long.valueOf(body));
      }
      catch (JMSException | NumberFormatException e)
      {
         // In a measurement context we swallow malformed messages rather than
         // trigger redelivery loops; production code would dead-letter them.
         throw new RuntimeException("Failed to process order event", e);
      }
   }
}
