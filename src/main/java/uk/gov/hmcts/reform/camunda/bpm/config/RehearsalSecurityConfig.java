package uk.gov.hmcts.reform.camunda.bpm.config;

import org.camunda.bpm.engine.ProcessEngine;
import org.camunda.bpm.engine.authorization.Authorization;
import org.camunda.bpm.engine.authorization.Permission;
import org.camunda.bpm.engine.authorization.Permissions;
import org.camunda.bpm.engine.authorization.Resources;
import org.camunda.bpm.engine.rest.security.auth.ProcessEngineAuthenticationFilter;
import org.camunda.bpm.engine.rest.security.auth.impl.ContainerBasedAuthenticationProvider;
import org.camunda.bpm.webapp.impl.security.auth.ContainerBasedAuthenticationFilter;
import org.springframework.beans.factory.annotation.Value;
import org.springframework.boot.ApplicationRunner;
import org.springframework.boot.autoconfigure.condition.ConditionalOnProperty;
import org.springframework.boot.web.servlet.FilterRegistrationBean;
import org.springframework.context.annotation.Bean;
import org.springframework.context.annotation.Configuration;
import org.springframework.core.annotation.Order;
import org.springframework.http.HttpMethod;
import org.springframework.security.config.Customizer;
import org.springframework.security.config.annotation.web.builders.HttpSecurity;
import org.springframework.security.config.http.SessionCreationPolicy;
import org.springframework.security.core.userdetails.User;
import org.springframework.security.crypto.factory.PasswordEncoderFactories;
import org.springframework.security.provisioning.InMemoryUserDetailsManager;
import org.springframework.security.web.SecurityFilterChain;
import org.springframework.security.web.util.matcher.RegexRequestMatcher;

import java.nio.charset.StandardCharsets;

@Configuration
@ConditionalOnProperty("camunda.rehearsal.role")
public class RehearsalSecurityConfig {

    private static final String REVIEWER = "rehearsal-reviewer";
    private static final String OPERATOR = "rehearsal-smoke-operator";
    private static final String AUTH_PROVIDER = ContainerBasedAuthenticationProvider.class.getName();
    private static final RegexRequestMatcher REST = RegexRequestMatcher.regexMatcher("/engine-rest(?:/[^?]*)?(?:\\?.*)?");

    @Bean
    @Order(0)
    public SecurityFilterChain rehearsalFilterChain(
        HttpSecurity http, @Value("${camunda.rehearsal.role}") String role,
        @Value("${camunda.rehearsal.password}") String password
    ) throws Exception {
        boolean api = isApi(role);
        if (password.length() < 24 || password.getBytes(StandardCharsets.UTF_8).length > 72) {
            throw new IllegalArgumentException("Rehearsal password must be at least 24 characters and at most 72 bytes");
        }
        var encoder = PasswordEncoderFactories.createDelegatingPasswordEncoder();
        var users = new InMemoryUserDetailsManager(
            User.withUsername(api ? OPERATOR : REVIEWER).password(encoder.encode(password))
                .roles("REHEARSAL").build()
        );
        http.userDetailsService(users)
            .sessionManagement(session -> session.sessionCreationPolicy(SessionCreationPolicy.STATELESS))
            .httpBasic(Customizer.withDefaults())
            .authorizeHttpRequests(requests -> {
                requests.requestMatchers(RegexRequestMatcher.regexMatcher("/health(?:/[^?]*)?(?:\\?.*)?")).permitAll();
                if (api) {
                    requests.requestMatchers(REST).authenticated();
                } else {
                    // Keep workflow execution in the smoke environment rather than on restored data.
                    requests.requestMatchers(REST).denyAll()
                        .requestMatchers(HttpMethod.GET).authenticated()
                        .requestMatchers(HttpMethod.HEAD).authenticated();
                }
                requests.anyRequest().denyAll();
            });
        if (api) {
            http.csrf(csrf -> csrf.ignoringRequestMatchers(REST));
        }
        return http.build();
    }

    @Bean
    @ConditionalOnProperty(name = "camunda.rehearsal.role", havingValue = "api")
    public FilterRegistrationBean<ProcessEngineAuthenticationFilter> rehearsalApiAuthentication() {
        var filter = new FilterRegistrationBean<>(new ProcessEngineAuthenticationFilter());
        filter.addInitParameter("authentication-provider", AUTH_PROVIDER);
        filter.setOrder(102);
        filter.addUrlPatterns("/engine-rest/*");
        return filter;
    }

    @Bean
    @ConditionalOnProperty(name = "camunda.rehearsal.role", havingValue = "ui")
    public FilterRegistrationBean<ContainerBasedAuthenticationFilter> rehearsalCockpitAuthentication() {
        var filter = new FilterRegistrationBean<>(new ContainerBasedAuthenticationFilter());
        filter.addInitParameter("authentication-provider", AUTH_PROVIDER);
        filter.setOrder(101);
        filter.addUrlPatterns("/app/*", "/api/*");
        return filter;
    }

    @Bean
    public ApplicationRunner rehearsalPermissions(
        ProcessEngine engine, @Value("${camunda.rehearsal.role}") String role
    ) {
        return args -> {
            boolean api = isApi(role);
            String username = api ? OPERATOR : REVIEWER;
            var identities = engine.getIdentityService();
            if (identities.createUserQuery().userId(username).singleResult() == null) {
                var user = identities.newUser(username);
                user.setFirstName(api ? "Rehearsal smoke operator" : "Rehearsal reviewer");
                identities.saveUser(user);
            }
            if (api) {
                for (Resources resource : new Resources[]{Resources.DEPLOYMENT, Resources.PROCESS_DEFINITION,
                    Resources.PROCESS_INSTANCE}) {
                    grant(engine, OPERATOR, resource, Authorization.ANY, Permissions.ALL);
                }
            } else {
                grant(engine, REVIEWER, Resources.APPLICATION, "cockpit", Permissions.ACCESS);
                grant(engine, REVIEWER, Resources.USER, REVIEWER, Permissions.READ);
                grant(engine, REVIEWER, Resources.PROCESS_DEFINITION, Authorization.ANY,
                    Permissions.READ, Permissions.READ_INSTANCE, Permissions.READ_HISTORY);
                for (Resources resource : new Resources[]{Resources.DEPLOYMENT, Resources.PROCESS_INSTANCE,
                    Resources.TASK, Resources.DECISION_DEFINITION}) {
                    grant(engine, REVIEWER, resource, Authorization.ANY, Permissions.READ);
                }
            }
        };
    }

    private static boolean isApi(String role) {
        return switch (role) {
            case "api" -> true;
            case "ui" -> false;
            default -> throw new IllegalArgumentException("Invalid rehearsal role");
        };
    }

    private static void grant(ProcessEngine engine, String user, Resources resource, String resourceId,
                              Permission... permissions) {
        var service = engine.getAuthorizationService();
        Authorization grant = service.createAuthorizationQuery().authorizationType(Authorization.AUTH_TYPE_GRANT)
            .userIdIn(user).resourceType(resource).resourceId(resourceId).singleResult();
        if (grant == null) {
            grant = service.createNewAuthorization(Authorization.AUTH_TYPE_GRANT);
            grant.setUserId(user);
            grant.setResource(resource);
            grant.setResourceId(resourceId);
        }
        grant.setPermissions(permissions);
        service.saveAuthorization(grant);
    }
}
