package uk.gov.hmcts.reform.camunda.bpm.config;

import org.camunda.bpm.engine.rest.security.auth.ProcessEngineAuthenticationFilter;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.web.servlet.FilterRegistrationBean;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.annotation.Order;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.annotation.web.configuration.EnableWebSecurity;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.web.util.matcher.RegexRequestMatcher;
import uk.gov.hmcts.reform.authorisation.ServiceAuthorisationApi;
import uk.gov.hmcts.reform.authorisation.validators.AuthTokenValidator;
import uk.gov.hmcts.reform.authorisation.validators.ServiceAuthTokenValidator;

@Configuration
@ConditionalOnProperty(prefix = "camunda.api.auth", name = "enabled", matchIfMissing = false, havingValue = "true")
@EnableWebSecurity
@Order(101)
public class WebSecurityApiConfig {

    @Bean
    @SuppressWarnings("java:S4502")
    @Order(2)
    public SecurityFilterChain apiFilterChain(
        HttpSecurity http, @Value("${camunda.api.auth.allowed-service:}") String allowedService
    ) throws Exception {
        http.csrf(csrf -> csrf.disable())
                .authorizeHttpRequests(requests -> {
                    if (allowedService.isEmpty()) {
                        requests.anyRequest().anonymous();
                    } else {
                        requests.requestMatchers(
                            RegexRequestMatcher.regexMatcher("/(?:engine-rest|health)(?:/[^?]*)?(?:\\?.*)?")
                        ).anonymous()
                            .anyRequest().denyAll();
                    }
                })
                .httpBasic(httpBasic -> httpBasic.disable());
        return http.build();
    }

    @Bean
    public FilterRegistrationBean<ProcessEngineAuthenticationFilter> authenticationFilter() {
        FilterRegistrationBean<ProcessEngineAuthenticationFilter> filterRegistration = new FilterRegistrationBean<>();
        filterRegistration.setFilter(new ProcessEngineAuthenticationFilter());
        filterRegistration.addInitParameter("authentication-provider",
            "uk.gov.hmcts.reform.camunda.bpm.filter.SpringSecurityApiAuthenticationProvider");
        filterRegistration.setOrder(102); // make sure the filter is registered after the Spring Security Filter Chain
        filterRegistration.addUrlPatterns("/engine-rest/*");
        return filterRegistration;
    }


    @Bean
    public AuthTokenValidator authTokenValidator(ServiceAuthorisationApi authorisationApi) {
        return new ServiceAuthTokenValidator(authorisationApi);
    }
}